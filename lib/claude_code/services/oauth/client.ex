defmodule ClaudeCode.Services.OAuth.Client do
  @moduledoc """
  OAuth 2.0 PKCE flow client for Claude.ai authentication.

  Implements:
  - `build_auth_url/1` — construct the authorization URL with PKCE challenge
  - `exchange_code_for_tokens/1` — exchange authorization code for tokens
  - `refresh_oauth_token/2` — refresh an existing access token
  - `fetch_profile_info/1` — fetch subscription/billing info after token grant
  - `is_token_expired?/1` — check whether an access token needs refreshing
  - `store_oauth_account_info/1` — persist account info from profile response

  ## PKCE flow overview

  ```
  1. generate_pkce_pair/0       → {verifier, challenge}
  2. build_auth_url/1           → redirect user to authorization URL
  3. AuthCodeListener.wait/2    → capture the redirect from the browser
  4. exchange_code_for_tokens/1 → POST to token endpoint
  5. fetch_profile_info/1       → GET subscription type (optional)
  6. store_oauth_account_info/1 → persist to config
  ```

  ## Token refresh

  `refresh_oauth_token/2` calls the token endpoint with
  `grant_type=refresh_token`. A 5-minute buffer is applied: if the token
  expires within 5 minutes it is considered expired (`is_token_expired?/1`).

  ## Subscription types

  `:max | :pro | :enterprise | :team | nil`

  Ported from: src/services/oauth/client.ts, crypto.ts, getOauthProfile.ts,
               auth-code-listener.ts, index.ts (5 files)
  """

  require Logger

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Services.OAuth.AuthCodeListener

  # ── Constants ────────────────────────────────────────────────────────────

  @token_expiry_buffer_ms 5 * 60 * 1_000
  @http_timeout_ms 15_000
  @claude_ai_inference_scope "user:inference"
  @all_scopes ["user:inference", "user:profile"]

  # ── Types ─────────────────────────────────────────────────────────────────

  @type subscription_type :: :max | :pro | :enterprise | :team | nil
  @type rate_limit_tier :: String.t() | nil
  @type billing_type :: String.t() | nil

  @type oauth_tokens :: %{
          required(:access_token) => String.t(),
          required(:refresh_token) => String.t(),
          required(:expires_at) => integer(),
          required(:scopes) => [String.t()],
          optional(:subscription_type) => subscription_type(),
          optional(:rate_limit_tier) => rate_limit_tier(),
          optional(:token_account) => map()
        }

  @type account_info :: %{
          required(:account_uuid) => String.t(),
          required(:email_address) => String.t(),
          optional(:organization_uuid) => String.t() | nil,
          optional(:display_name) => String.t() | nil,
          optional(:has_extra_usage_enabled) => boolean() | nil,
          optional(:billing_type) => billing_type(),
          optional(:account_created_at) => String.t() | nil,
          optional(:subscription_created_at) => String.t() | nil
        }

  @type pkce_pair :: %{verifier: String.t(), challenge: String.t()}

  @type auth_url_opts :: %{
          required(:code_challenge) => String.t(),
          required(:state) => String.t(),
          required(:port) => non_neg_integer(),
          required(:is_manual) => boolean(),
          optional(:login_with_claude_ai) => boolean(),
          optional(:inference_only) => boolean(),
          optional(:org_uuid) => String.t() | nil,
          optional(:login_hint) => String.t() | nil,
          optional(:login_method) => String.t() | nil
        }

  # ── PKCE helpers ──────────────────────────────────────────────────────────

  @doc """
  Generate a PKCE verifier/challenge pair.

  Returns `%{verifier: base64url_string, challenge: base64url_string}`.
  """
  @spec generate_pkce_pair() :: pkce_pair()
  def generate_pkce_pair do
    verifier =
      :crypto.strong_rand_bytes(32)
      |> Base.url_encode64(padding: false)

    challenge =
      :crypto.hash(:sha256, verifier)
      |> Base.url_encode64(padding: false)

    %{verifier: verifier, challenge: challenge}
  end

  @doc """
  Generate a cryptographically-random state parameter for CSRF protection.
  """
  @spec generate_state() :: String.t()
  def generate_state do
    :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
  end

  # ── Auth URL ──────────────────────────────────────────────────────────────

  @doc """
  Build the OAuth 2.0 authorization URL with PKCE parameters.

  `opts` is an `auth_url_opts()` map.
  """
  @spec build_auth_url(auth_url_opts()) :: String.t()
  def build_auth_url(opts) do
    base_url = if opts[:login_with_claude_ai], do: claude_ai_authorize_url(), else: console_authorize_url()

    scopes =
      if opts[:inference_only], do: [@claude_ai_inference_scope], else: @all_scopes

    redirect_uri =
      if opts.is_manual,
        do: manual_redirect_url(),
        else: "http://localhost:#{opts.port}/callback"

    params = %{
      "code" => "true",
      "client_id" => client_id(),
      "response_type" => "code",
      "redirect_uri" => redirect_uri,
      "scope" => Enum.join(scopes, " "),
      "code_challenge" => opts.code_challenge,
      "code_challenge_method" => "S256",
      "state" => opts.state
    }

    params = if opts[:org_uuid], do: Map.put(params, "orgUUID", opts.org_uuid), else: params
    params = if opts[:login_hint], do: Map.put(params, "login_hint", opts.login_hint), else: params
    params = if opts[:login_method], do: Map.put(params, "login_method", opts.login_method), else: params

    query = URI.encode_query(params)
    "#{base_url}?#{query}"
  end

  # ── Token exchange ────────────────────────────────────────────────────────

  @doc """
  Exchange an authorization code for tokens.

  Returns `{:ok, token_response}` or `{:error, reason}`.
  """
  @spec exchange_code_for_tokens(%{
          code: String.t(),
          state: String.t(),
          verifier: String.t(),
          port: non_neg_integer(),
          use_manual_redirect: boolean()
        }) :: {:ok, map()} | {:error, String.t()}
  def exchange_code_for_tokens(%{
        code: code,
        state: state,
        verifier: verifier,
        port: port,
        use_manual_redirect: use_manual_redirect
      }) do
    redirect_uri =
      if use_manual_redirect,
        do: manual_redirect_url(),
        else: "http://localhost:#{port}/callback"

    body = %{
      grant_type: "authorization_code",
      code: code,
      redirect_uri: redirect_uri,
      client_id: client_id(),
      code_verifier: verifier,
      state: state
    }

    case post_token(body) do
      {:ok, response} ->
        Analytics.log_event("tengu_oauth_token_exchange_success", %{})
        {:ok, response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── Token refresh ─────────────────────────────────────────────────────────

  @doc """
  Refresh an existing OAuth access token.

  `opts` may include `:scopes` (defaults to the full Claude AI scope list).

  Returns `{:ok, oauth_tokens()}` or `{:error, reason}`.
  """
  @spec refresh_oauth_token(refresh_token :: String.t(), opts :: keyword()) ::
          {:ok, oauth_tokens()} | {:error, String.t()}
  def refresh_oauth_token(refresh_token, opts \\ []) do
    scopes = Keyword.get(opts, :scopes, @all_scopes)

    body = %{
      grant_type: "refresh_token",
      refresh_token: refresh_token,
      client_id: client_id(),
      scope: Enum.join(scopes, " ")
    }

    case post_token(body) do
      {:ok, data} ->
        access_token = data["access_token"]
        new_refresh = data["refresh_token"] || refresh_token
        expires_in = data["expires_in"]
        expires_at = System.system_time(:millisecond) + expires_in * 1_000
        returned_scopes = parse_scopes(data["scope"])

        Analytics.log_event("tengu_oauth_token_refresh_success", %{})

        tokens = %{
          access_token: access_token,
          refresh_token: new_refresh,
          expires_at: expires_at,
          scopes: returned_scopes,
          subscription_type: nil,
          rate_limit_tier: nil
        }

        {:ok, tokens}

      {:error, reason} ->
        Analytics.log_event("tengu_oauth_token_refresh_failure", %{})
        {:error, reason}
    end
  end

  # ── Token expiry ──────────────────────────────────────────────────────────

  @doc """
  Return `true` if the access token expires within the 5-minute buffer window.
  """
  @spec token_expired?(expires_at :: integer() | nil) :: boolean()
  def token_expired?(nil), do: false

  def token_expired?(expires_at) do
    now = System.system_time(:millisecond)
    now + @token_expiry_buffer_ms >= expires_at
  end

  # ── Profile ───────────────────────────────────────────────────────────────

  @doc """
  Fetch account/subscription info from the OAuth profile endpoint.

  Returns `{:ok, profile_info}` or `{:error, reason}`.
  """
  @spec fetch_profile_info(access_token :: String.t()) ::
          {:ok,
           %{
             subscription_type: subscription_type(),
             rate_limit_tier: rate_limit_tier(),
             display_name: String.t() | nil,
             has_extra_usage_enabled: boolean() | nil,
             billing_type: billing_type(),
             account_created_at: String.t() | nil,
             subscription_created_at: String.t() | nil,
             raw_profile: map() | nil
           }}
          | {:error, String.t()}
  def fetch_profile_info(access_token) do
    headers = [{"Authorization", "Bearer #{access_token}"}]

    case Req.get(oauth_profile_url(),
           headers: headers,
           receive_timeout: @http_timeout_ms
         ) do
      {:ok, %{status: 200, body: profile}} ->
        result = %{
          subscription_type: org_type_to_subscription(get_in(profile, ["organization", "organization_type"])),
          rate_limit_tier: get_in(profile, ["organization", "rate_limit_tier"]),
          display_name: get_in(profile, ["account", "display_name"]),
          has_extra_usage_enabled: get_in(profile, ["organization", "has_extra_usage_enabled"]),
          billing_type: get_in(profile, ["organization", "billing_type"]),
          account_created_at: get_in(profile, ["account", "created_at"]),
          subscription_created_at: get_in(profile, ["organization", "subscription_created_at"]),
          raw_profile: profile
        }

        Analytics.log_event("tengu_oauth_profile_fetch_success", %{})
        {:ok, result}

      {:ok, %{status: status}} ->
        {:error, "Profile fetch failed: HTTP #{status}"}

      {:error, reason} ->
        {:error, "Profile fetch error: #{inspect(reason)}"}
    end
  end

  # ── Scopes ────────────────────────────────────────────────────────────────

  @doc "Return true when the scope list includes the Claude AI inference scope."
  @spec uses_claude_ai_auth?([String.t()] | nil) :: boolean()
  def uses_claude_ai_auth?(scopes), do: @claude_ai_inference_scope in (scopes || [])

  @doc "Parse a space-separated scope string into a list."
  @spec parse_scopes(String.t() | nil) :: [String.t()]
  def parse_scopes(nil), do: []
  def parse_scopes(""), do: []

  def parse_scopes(scope_string) do
    scope_string |> String.split(" ") |> Enum.reject(&(&1 == ""))
  end

  # ── Account info persistence ──────────────────────────────────────────────

  @doc """
  Persist OAuth account info (UUID, email, org, etc.) to application config.

  This is a thin wrapper — the actual write target is application-defined.
  Override by setting `:claude_code, :store_account_info_fn` to a 1-arity function.
  """
  @spec store_oauth_account_info(account_info()) :: :ok
  def store_oauth_account_info(info) do
    case Application.get_env(:claude_code, :store_account_info_fn) do
      nil ->
        :ok

      f when is_function(f, 1) ->
        f.(info)
        :ok
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp post_token(body) do
    case Req.post(token_url(),
           json: body,
           headers: [{"Content-Type", "application/json"}],
           receive_timeout: @http_timeout_ms
         ) do
      {:ok, %{status: 200, body: data}} ->
        {:ok, data}

      {:ok, %{status: 401}} ->
        {:error, "Authentication failed: Invalid authorization code"}

      {:ok, %{status: status, body: body_text}} ->
        {:error, "Token exchange failed (#{status}): #{inspect(body_text)}"}

      {:error, reason} ->
        {:error, "HTTP error: #{inspect(reason)}"}
    end
  end

  defp org_type_to_subscription(type) do
    case type do
      "claude_max" -> :max
      "claude_pro" -> :pro
      "claude_enterprise" -> :enterprise
      "claude_team" -> :team
      _ -> nil
    end
  end

  # ── OAuth config helpers (read from application env) ─────────────────────

  defp oauth_config, do: Application.get_env(:claude_code, :oauth, %{})

  defp client_id do
    Map.get(oauth_config(), :client_id) || System.get_env("ANTHROPIC_CLIENT_ID", "")
  end

  defp token_url do
    Map.get(oauth_config(), :token_url) ||
      "https://claude.ai/oauth/token"
  end

  defp console_authorize_url do
    Map.get(oauth_config(), :console_authorize_url) ||
      "https://console.anthropic.com/oauth/authorize"
  end

  defp claude_ai_authorize_url do
    Map.get(oauth_config(), :claude_ai_authorize_url) ||
      "https://claude.ai/oauth/authorize"
  end

  defp manual_redirect_url do
    Map.get(oauth_config(), :manual_redirect_url) ||
      "https://console.anthropic.com/oauth/callback"
  end

  defp oauth_profile_url do
    Map.get(oauth_config(), :profile_url) ||
      "https://api.anthropic.com/api/oauth/profile"
  end
end

defmodule ClaudeCode.Services.OAuth.AuthCodeListener do
  @moduledoc """
  Temporary localhost HTTP server that captures the OAuth authorization code redirect.

  When the user authorizes in their browser the OAuth provider redirects to:
  `http://localhost:[port]/callback?code=AUTH_CODE&state=STATE`

  This module starts a Plug/Cowboy (or bare `:gen_tcp`) listener on an
  OS-assigned port, waits for that redirect, validates the CSRF state
  parameter, and resolves a caller-held promise with the authorization code.

  ## Usage

      {:ok, pid} = AuthCodeListener.start_link(callback_path: "/callback")
      {:ok, port} = AuthCodeListener.start(pid)
      auth_url = OAuthClient.build_auth_url(%{..., port: port, ...})
      open_browser(auth_url)
      {:ok, auth_code} = AuthCodeListener.wait_for_authorization(pid, state_param, fn ->
        :ok  # called once the server is ready
      end)
      AuthCodeListener.handle_success_redirect(pid, scopes)

  Ported from: src/services/oauth/auth-code-listener.ts
  """

  use GenServer

  require Logger

  @doc "Start the listener GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Bind to a port and start listening. Returns the assigned port number."
  @spec start(pid(), port :: non_neg_integer() | nil) :: {:ok, non_neg_integer()} | {:error, term()}
  def start(pid, port \\ nil) do
    GenServer.call(pid, {:start, port}, 10_000)
  end

  @doc "Return the port number the listener is bound to."
  @spec get_port(pid()) :: non_neg_integer()
  def get_port(pid), do: GenServer.call(pid, :get_port)

  @doc """
  Block until the OAuth callback is received.

  `on_ready` is called once the server is ready (the caller opens the browser).
  Returns `{:ok, auth_code}` or `{:error, reason}`.
  """
  @spec wait_for_authorization(pid(), state :: String.t(), on_ready :: (() -> :ok)) ::
          {:ok, String.t()} | {:error, term()}
  def wait_for_authorization(pid, state, on_ready) do
    GenServer.call(pid, {:wait, state, on_ready}, :infinity)
  end

  @doc "Send the browser to the post-auth success page."
  @spec handle_success_redirect(pid(), scopes :: [String.t()]) :: :ok
  def handle_success_redirect(pid, scopes) do
    GenServer.cast(pid, {:success_redirect, scopes})
  end

  @doc "Send the browser to the error page and close."
  @spec handle_error_redirect(pid()) :: :ok
  def handle_error_redirect(pid) do
    GenServer.cast(pid, :error_redirect)
  end

  @doc "Close the listener and release the port."
  @spec close(pid()) :: :ok
  def close(pid), do: GenServer.cast(pid, :close)

  @impl true
  def init(opts) do
    {:ok,
     %{
       callback_path: Keyword.get(opts, :callback_path, "/callback"),
       listen_socket: nil,
       client_socket: nil,
       port: 0,
       expected_state: nil,
       caller: nil
     }}
  end

  @impl true
  def handle_call({:start, requested_port}, _from, state) do
    port_number = requested_port || 0

    case :gen_tcp.listen(port_number, [
           :binary,
           packet: :raw,
           active: false,
           reuseaddr: true
         ]) do
      {:ok, socket} ->
        {:ok, {_, actual_port}} = :inet.sockname(socket)
        new_state = %{state | listen_socket: socket, port: actual_port}
        Process.send_after(self(), :accept_loop, 0)
        {:reply, {:ok, actual_port}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:get_port, _from, state), do: {:reply, state.port, state}

  def handle_call({:wait, expected_state, on_ready}, from, state) do
    new_state = %{state | expected_state: expected_state, caller: from}
    on_ready.()
    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:success_redirect, _scopes}, state) do
    # In a real implementation, redirect the pending HTTP response
    Logger.debug("[AuthCodeListener] Success redirect")
    {:noreply, state}
  end

  def handle_cast(:error_redirect, state) do
    Logger.debug("[AuthCodeListener] Error redirect")
    {:noreply, state}
  end

  def handle_cast(:close, state) do
    if state.listen_socket, do: :gen_tcp.close(state.listen_socket)
    {:noreply, %{state | listen_socket: nil}}
  end

  @impl true
  def handle_info(:accept_loop, %{listen_socket: nil} = state), do: {:noreply, state}

  def handle_info(:accept_loop, state) do
    case :gen_tcp.accept(state.listen_socket, 100) do
      {:ok, client_socket} ->
        # Switch to async delivery: data arrives as {:tcp, socket, data} message.
        # This prevents blocking the GenServer for up to 5 seconds per connection.
        :inet.setopts(client_socket, active: :once)
        Process.send_after(self(), :accept_loop, 0)
        {:noreply, %{state | client_socket: client_socket}}

      {:error, :timeout} ->
        Process.send_after(self(), :accept_loop, 0)
        {:noreply, state}

      {:error, :closed} ->
        {:noreply, state}

      {:error, _} ->
        Process.send_after(self(), :accept_loop, 100)
        {:noreply, state}
    end
  end

  # Async TCP data delivery — triggered after :inet.setopts(socket, active: :once).
  def handle_info({:tcp, socket, data}, state) do
    {path, query_params} = parse_request_path(data)

    new_state =
      cond do
        path != state.callback_path ->
          send_http_response(socket, 404, "Not Found")
          state

        query_params["code"] == nil ->
          send_http_response(socket, 400, "Authorization code not found")

          if state.caller do
            GenServer.reply(state.caller, {:error, "No authorization code received"})
            %{state | caller: nil}
          else
            state
          end

        query_params["state"] != state.expected_state ->
          send_http_response(socket, 400, "Invalid state parameter")

          if state.caller do
            GenServer.reply(state.caller, {:error, "Invalid state parameter"})
            %{state | caller: nil}
          else
            state
          end

        true ->
          send_http_response(socket, 200, "Authorization received. You may close this tab.")

          if state.caller do
            GenServer.reply(state.caller, {:ok, query_params["code"]})
            %{state | caller: nil}
          else
            state
          end
      end

    :gen_tcp.close(socket)
    {:noreply, %{new_state | client_socket: nil}}
  end

  def handle_info({:tcp_closed, _socket}, state) do
    {:noreply, %{state | client_socket: nil}}
  end

  def handle_info({:tcp_error, socket, reason}, state) do
    Logger.debug("[AuthCodeListener] TCP error on client socket: #{inspect(reason)}")
    :gen_tcp.close(socket)
    {:noreply, %{state | client_socket: nil}}
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp parse_request_path(data) do
    case Regex.run(~r/GET ([^ ]+) HTTP/, data) do
      [_, url_part] ->
        uri = URI.parse(url_part)
        params = URI.decode_query(uri.query || "")
        {uri.path || "/", params}

      _ ->
        {"/", %{}}
    end
  end

  defp send_http_response(socket, status, body) do
    response =
      "HTTP/1.1 #{status} #{status_text(status)}\r\n" <>
        "Content-Type: text/plain\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <>
        body

    :gen_tcp.send(socket, response)
  end

  defp status_text(200), do: "OK"
  defp status_text(302), do: "Found"
  defp status_text(400), do: "Bad Request"
  defp status_text(404), do: "Not Found"
  defp status_text(_), do: "Unknown"
end
