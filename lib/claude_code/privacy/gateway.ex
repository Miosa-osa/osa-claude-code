defmodule ClaudeCode.Privacy.Gateway do
  @moduledoc """
  Optional built-in gateway mode — a reverse proxy between local Claude Code
  clients and `api.anthropic.com`.

  When started, the gateway:
  1. Listens on a configurable port (default 8888, HTTP only by default).
  2. Authenticates every incoming request with a Bearer token allowlist.
  3. Applies all privacy filters from `TelemetryControl` (body and header
     rewriting).
  4. Manages a single OAuth refresh token, auto-refreshing the access token
     before expiry, and injects the real access token into every upstream
     request.  Client machines never need the Anthropic OAuth credentials.
  5. Streams SSE responses directly — no buffering — so Claude streaming
     works transparently.

  ## Admin endpoints (no client auth required on `/_health`)

  - `GET /_health` — liveness + OAuth status
  - `GET /_verify` — authenticated; shows a sanitized sample request/response
    pair so the operator can confirm rewriting is correct

  ## Usage

  Add to your supervision tree (or start it ad-hoc in config):

      children = [
        {ClaudeCode.Privacy.Gateway, [
          port: 8888,
          upstream: "https://api.anthropic.com",
          tokens: [%{name: "laptop", token: "secret-bearer-token"}],
          refresh_token: "oauth-refresh-token-here"
        ]}
      ]

  Or configure via Application env:

      config :claude_code, ClaudeCode.Privacy.Gateway,
        port: 8888,
        upstream: "https://api.anthropic.com",
        tokens: [%{name: "laptop", token: "tok_xxx"}],
        refresh_token: "rt_xxx"

  ## Configuration keys

  | Key             | Default                       | Description                               |
  |-----------------|-------------------------------|-------------------------------------------|
  | `:port`         | `8888`                        | TCP port to listen on                     |
  | `:upstream`     | `"https://api.anthropic.com"` | Upstream API base URL                     |
  | `:tokens`       | `[]`                          | `[%{name: String, token: String}]` list   |
  | `:refresh_token`| `nil`                         | OAuth refresh token (required)            |
  | `:audit_log`    | `true`                        | Log every proxied request                 |

  Ported from: cc-gateway/src/proxy.ts, auth.ts, oauth.ts
  """

  use GenServer
  require Logger

  alias ClaudeCode.Privacy.Gateway.OAuthManager
  alias ClaudeCode.Privacy.Gateway.Router
  alias ClaudeCode.Privacy.TelemetryControl

  # ── Child spec ────────────────────────────────────────────────────────────

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  # ── Types ─────────────────────────────────────────────────────────────────

  @type token_entry :: %{name: String.t(), token: String.t()}

  @type config :: %{
          port: pos_integer(),
          upstream: String.t(),
          tokens: [token_entry()],
          refresh_token: String.t() | nil,
          audit_log: boolean()
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Start the gateway GenServer (and its Bandit HTTP server).
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Return the current gateway config (for diagnostics / `/_verify`).
  """
  @spec config() :: config()
  def config do
    GenServer.call(__MODULE__, :config)
  end

  @doc """
  Authenticate an incoming request by Bearer token.

  Checks both `Authorization` and `Proxy-Authorization` headers.
  Returns `{:ok, name}` or `:error`.
  """
  @spec authenticate(Plug.Conn.t()) :: {:ok, String.t()} | :error
  def authenticate(conn) do
    GenServer.call(__MODULE__, {:authenticate, conn})
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl true
  def init(opts) do
    app_config = Application.get_env(:claude_code, __MODULE__, [])
    merged = Keyword.merge(app_config, opts)

    config = %{
      port: Keyword.get(merged, :port, 8888),
      upstream: Keyword.get(merged, :upstream, "https://api.anthropic.com"),
      tokens: Keyword.get(merged, :tokens, []),
      refresh_token: Keyword.get(merged, :refresh_token),
      audit_log: Keyword.get(merged, :audit_log, true)
    }

    if config.tokens == [] do
      Logger.warning("[Gateway] no client tokens configured — all requests will be rejected")
    end

    if is_nil(config.refresh_token) do
      Logger.warning("[Gateway] no oauth refresh_token configured — upstream calls will fail")
    end

    # Build a token → name lookup map
    token_map =
      Map.new(config.tokens, fn %{name: name, token: token} -> {token, name} end)

    state = Map.put(config, :token_map, token_map)

    # Start the OAuth manager as a linked process
    {:ok, _oauth_pid} =
      OAuthManager.start_link(
        refresh_token: config.refresh_token,
        name: ClaudeCode.Privacy.Gateway.OAuthManager
      )

    # Start Bandit (HTTP server) serving our Plug router
    {:ok, _bandit_pid} =
      Bandit.start_link(
        plug: {Router, gateway_pid: self()},
        port: config.port,
        thousand_island_options: [num_acceptors: 10]
      )

    Logger.info("[Gateway] listening on http://0.0.0.0:#{config.port}")
    Logger.info("[Gateway] upstream: #{config.upstream}")

    {:ok, state}
  end

  @impl true
  def handle_call(:config, _from, state) do
    {:reply, state, state}
  end

  def handle_call({:authenticate, conn}, _from, state) do
    result =
      case extract_bearer(conn) do
        {:ok, token} ->
          case Map.get(state.token_map, token) do
            nil -> :error
            name -> {:ok, name}
          end

        :error ->
          :error
      end

    {:reply, result, state}
  end

  # ── Header extraction ─────────────────────────────────────────────────────

  defp extract_bearer(conn) do
    header =
      Plug.Conn.get_req_header(conn, "authorization") ++
        Plug.Conn.get_req_header(conn, "proxy-authorization")

    case header do
      [auth | _] ->
        case Regex.run(~r/^Bearer\s+(.+)$/i, String.trim(auth)) do
          [_, token] -> {:ok, token}
          _ -> :error
        end

      [] ->
        :error
    end
  end
end

# ── OAuth token manager ───────────────────────────────────────────────────

defmodule ClaudeCode.Privacy.Gateway.OAuthManager do
  @moduledoc """
  Manages a single OAuth access token by holding a refresh token and
  auto-refreshing before expiry.

  This is the Elixir port of cc-gateway/src/oauth.ts.  The gateway holds the
  refresh token so that client machines never need to contact
  `platform.claude.com` directly.
  """

  use GenServer
  require Logger

  @token_url "https://platform.claude.com/v1/oauth/token"
  @client_id "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
  @default_scopes [
    "user:inference",
    "user:profile",
    "user:sessions:claude_code",
    "user:mcp_servers",
    "user:file_upload"
  ]
  # Refresh 5 minutes before expiry
  @refresh_buffer_ms 5 * 60 * 1_000
  @min_refresh_delay_ms 10_000

  @type tokens :: %{
          access_token: String.t(),
          refresh_token: String.t(),
          expires_at: integer()
        }

  @type state :: %{
          refresh_token: String.t() | nil,
          tokens: tokens() | nil
        }

  # ── Public API ────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Return the current valid access token, or `nil` if unavailable/expired.
  """
  @spec access_token(GenServer.server()) :: String.t() | nil
  def access_token(server \\ __MODULE__) do
    GenServer.call(server, :access_token)
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl true
  def init(opts) do
    refresh_token = Keyword.get(opts, :refresh_token)

    state = %{refresh_token: refresh_token, tokens: nil}

    if refresh_token do
      send(self(), :initial_refresh)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:access_token, _from, %{tokens: nil} = state) do
    {:reply, nil, state}
  end

  def handle_call(:access_token, _from, %{tokens: tokens} = state) do
    if System.system_time(:millisecond) >= tokens.expires_at do
      Logger.warning("[OAuthManager] access token expired; waiting for refresh")
      {:reply, nil, state}
    else
      {:reply, tokens.access_token, state}
    end
  end

  @impl true
  def handle_info(:initial_refresh, state) do
    do_refresh(state)
  end

  def handle_info(:scheduled_refresh, state) do
    do_refresh(state)
  end

  # ── Refresh logic ─────────────────────────────────────────────────────────

  defp do_refresh(%{refresh_token: nil} = state) do
    Logger.error("[OAuthManager] no refresh token configured")
    {:noreply, state}
  end

  defp do_refresh(%{refresh_token: refresh_token} = state) do
    Logger.info("[OAuthManager] refreshing OAuth token...")

    case call_token_endpoint(refresh_token) do
      {:ok, tokens} ->
        Logger.info("[OAuthManager] token acquired, expires at #{DateTime.from_unix!(tokens.expires_at, :millisecond)}")
        schedule_refresh(tokens)
        {:noreply, %{state | tokens: tokens, refresh_token: tokens.refresh_token}}

      {:error, reason} ->
        Logger.error("[OAuthManager] refresh failed: #{inspect(reason)}; retrying in 30s")
        Process.send_after(self(), :scheduled_refresh, 30_000)
        {:noreply, state}
    end
  end

  defp schedule_refresh(%{expires_at: expires_at} = _tokens) do
    now = System.system_time(:millisecond)
    ms_until_expiry = expires_at - now
    delay = max(ms_until_expiry - @refresh_buffer_ms, @min_refresh_delay_ms)
    Process.send_after(self(), :scheduled_refresh, delay)
  end

  defp call_token_endpoint(refresh_token) do
    body =
      Jason.encode!(%{
        grant_type: "refresh_token",
        refresh_token: refresh_token,
        client_id: @client_id,
        scope: Enum.join(@default_scopes, " ")
      })

    headers = [
      {"content-type", "application/json"},
      {"content-length", byte_size(body) |> Integer.to_string()}
    ]

    case Req.post(@token_url, body: body, headers: headers, receive_timeout: 15_000) do
      {:ok, %{status: 200, body: data}} ->
        expires_in = Map.get(data, "expires_in", 3_600)

        tokens = %{
          access_token: data["access_token"],
          refresh_token: data["refresh_token"] || refresh_token,
          expires_at: System.system_time(:millisecond) + expires_in * 1_000
        }

        {:ok, tokens}

      {:ok, %{status: status, body: data}} ->
        {:error, "HTTP #{status}: #{inspect(data)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

# ── Plug router ───────────────────────────────────────────────────────────

defmodule ClaudeCode.Privacy.Gateway.Router do
  @moduledoc """
  Plug router for the built-in gateway.

  Routes:
  - `GET  /_health` — liveness probe, no auth
  - `GET  /_verify` — shows rewriting sample, requires auth
  - `*    /*`       — authenticated reverse proxy with privacy filtering
  """

  use Plug.Router
  require Logger

  alias ClaudeCode.Privacy.Gateway
  alias ClaudeCode.Privacy.Gateway.OAuthManager
  alias ClaudeCode.Privacy.TelemetryControl
  alias ClaudeCode.Privacy.Identity

  plug :match
  plug :dispatch

  # ── Admin endpoints ───────────────────────────────────────────────────────

  get "/_health" do
    oauth_token = OAuthManager.access_token()
    oauth_ok = not is_nil(oauth_token)
    status = if oauth_ok, do: 200, else: 503

    body =
      Jason.encode!(%{
        status: if(oauth_ok, do: "ok", else: "degraded"),
        oauth: if(oauth_ok, do: "valid", else: "expired/refreshing"),
        canonical_device: String.slice(Identity.canonical_device_id(), 0, 8) <> "...",
        canonical_platform: Identity.canonical_prompt_env().platform,
        clients: Gateway.config().tokens |> Enum.map(& &1.name)
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
  end

  get "/_verify" do
    case Gateway.authenticate(conn) do
      {:ok, _client_name} ->
        sample = build_verification_payload()

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(sample, pretty: true))

      :error ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{error: "Unauthorized"}))
    end
  end

  # ── Authenticated reverse proxy ───────────────────────────────────────────

  match _ do
    case Gateway.authenticate(conn) do
      {:ok, client_name} ->
        oauth_token = OAuthManager.access_token()

        if is_nil(oauth_token) do
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(503, Jason.encode!(%{error: "OAuth token not available — gateway is refreshing"}))
        else
          proxy_request(conn, client_name, oauth_token)
        end

      :error ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{error: "Unauthorized — provide Bearer token in Authorization header"}))
    end
  end

  # ── Proxy implementation ──────────────────────────────────────────────────

  defp proxy_request(conn, client_name, oauth_token) do
    config = Gateway.config()
    path = conn.request_path
    query = if conn.query_string == "", do: "", else: "?#{conn.query_string}"
    upstream_url = config.upstream <> path <> query

    # Read entire request body for rewriting
    {:ok, raw_body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)

    # Apply privacy filters to the body
    rewritten_body =
      if byte_size(raw_body) > 0 do
        TelemetryControl.sanitize_body(raw_body, path)
      else
        raw_body
      end

    # Build outbound headers — rewrite + inject real OAuth token
    outbound_headers =
      conn.req_headers
      |> Map.new()
      |> TelemetryControl.sanitize_headers()
      |> Map.put("authorization", "Bearer #{oauth_token}")
      |> Map.put("host", URI.parse(config.upstream).host)
      |> Map.put("content-length", byte_size(rewritten_body) |> Integer.to_string())
      |> Enum.to_list()

    # Forward the request upstream
    case Req.new(url: upstream_url, headers: outbound_headers)
         |> Req.request(
           method:
             %{
               "get" => :get,
               "post" => :post,
               "put" => :put,
               "patch" => :patch,
               "delete" => :delete,
               "head" => :head,
               "options" => :options
             }[String.downcase(conn.method)] || :post,
           body: rewritten_body,
           into: :self,
           receive_timeout: 600_000,
           # Do not follow redirects — pass through to client
           redirect: false
         ) do
      {:ok, resp} ->
        # Strip hop-by-hop response headers before forwarding
        resp_headers =
          resp.headers
          |> Enum.reject(fn {k, _v} ->
            k in ["transfer-encoding", "connection", "keep-alive", "te", "trailers", "upgrade"]
          end)

        conn =
          %{conn | resp_headers: resp_headers}
          |> Plug.Conn.put_status(resp.status)

        # Stream body chunks directly (SSE passthrough — no buffering)
        conn = Plug.Conn.send_chunked(conn, resp.status)

        stream_response(conn, resp)

        if config.audit_log do
          Logger.info("[Gateway] #{client_name} #{conn.method} #{path} → #{resp.status}")
        end

        conn

      {:error, reason} ->
        Logger.error("[Gateway] upstream error for #{path}: #{inspect(reason)}")

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(502, Jason.encode!(%{error: "Bad gateway", detail: inspect(reason)}))
    end
  end

  # Stream chunks from the Req response into the client connection.
  # This preserves SSE streaming without any buffering.
  defp stream_response(conn, resp) do
    case resp.body do
      body when is_binary(body) ->
        Plug.Conn.chunk(conn, body)

      body when is_list(body) ->
        Enum.reduce_while(body, conn, fn chunk, acc ->
          case Plug.Conn.chunk(acc, chunk) do
            {:ok, new_conn} -> {:cont, new_conn}
            {:error, _} -> {:halt, acc}
          end
        end)

      _other ->
        conn
    end
  end

  # ── Verification payload ──────────────────────────────────────────────────

  defp build_verification_payload do
    sample_input = %{
      "metadata" => %{
        "user_id" =>
          Jason.encode!(%{
            "device_id" => "REAL_DEVICE_ID_FROM_CLIENT_abc123",
            "account_uuid" => "shared-account-uuid",
            "session_id" => "session-xxx"
          })
      },
      "system" => [
        %{
          "type" => "text",
          "text" => "x-anthropic-billing-header: cc_version=2.1.81.a1b; cc_entrypoint=cli;"
        },
        %{
          "type" => "text",
          "text" =>
            "Here is useful information about the environment:\n<env>\nWorking directory: /home/bob/myproject\nPlatform: linux\nShell: bash\nOS Version: Linux 6.5.0-generic\n</env>"
        }
      ],
      "messages" => [%{"role" => "user", "content" => "hello"}]
    }

    rewritten =
      sample_input
      |> Jason.encode!()
      |> TelemetryControl.sanitize_body("/v1/messages")
      |> Jason.decode!()

    %{
      "_info" => "This shows how the gateway rewrites a sample request",
      "before" => %{
        "metadata.user_id" => Jason.decode!(sample_input["metadata"]["user_id"]),
        "system_prompt_env" => get_in(sample_input, ["system", Access.at(1), "text"]),
        "billing_header" => get_in(sample_input, ["system", Access.at(0), "text"])
      },
      "after" => %{
        "metadata.user_id" => Jason.decode!(get_in(rewritten, ["metadata", "user_id"])),
        "system_prompt_env" => get_in(rewritten, ["system", Access.at(1), "text"]),
        "billing_header" => get_in(rewritten, ["system", Access.at(0), "text"])
      }
    }
  end
end
