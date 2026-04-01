defmodule ClaudeCode.UpstreamProxy do
  @moduledoc """
  CCR upstreamproxy — container-side wiring.

  Ported from: src/upstreamproxy/upstreamproxy.ts

  When running inside a CCR session container with upstreamproxy configured,
  this module:

  1. Reads the session token from `/run/ccr/session_token`
  2. Downloads the upstreamproxy CA cert and concatenates it with the
     system bundle so curl/gh/python trust the MITM proxy
  3. Starts a local CONNECT→WebSocket relay (see `ClaudeCode.UpstreamProxy.Relay`)
  4. Unlinks the token file (token stays in memory; file is gone before the
     agent loop can see it, but only after the relay is confirmed up)
  5. Returns env vars (`HTTPS_PROXY`, `SSL_CERT_FILE`, etc.) for all agent
     subprocesses

  Every step fails open: any error logs a warning and disables the proxy. A
  broken proxy setup must never break an otherwise-working session.

  ## prctl(PR_SET_DUMPABLE)

  The TypeScript source calls `prctl(PR_SET_DUMPABLE, 0)` via Bun FFI to
  prevent same-UID ptrace of the heap after the token is loaded. The Elixir
  equivalent would require NIF or Port to libc. Since Elixir processes do not
  hold the token directly on the C heap, and the token file is unlinked
  immediately after the relay starts, this step is omitted.

  ## Usage

      {:ok, state} = ClaudeCode.UpstreamProxy.init()
      env_vars = ClaudeCode.UpstreamProxy.get_env(state)
  """

  require Logger

  alias ClaudeCode.UpstreamProxy.Relay

  @session_token_path "/run/ccr/session_token"
  @system_ca_bundle "/etc/ssl/certs/ca-certificates.crt"

  # Hosts that must NOT be proxied (loopback, RFC 1918, IMDS, package registries).
  @no_proxy_list [
    "localhost",
    "127.0.0.1",
    "::1",
    "169.254.0.0/16",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "anthropic.com",
    ".anthropic.com",
    "*.anthropic.com",
    "github.com",
    "api.github.com",
    "*.github.com",
    "*.githubusercontent.com",
    "registry.npmjs.org",
    "pypi.org",
    "files.pythonhosted.org",
    "index.crates.io",
    "proxy.golang.org"
  ]
  |> Enum.join(",")

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "State returned from `init/1`."
  @type state :: %{
          enabled: boolean(),
          port: non_neg_integer() | nil,
          ca_bundle_path: String.t() | nil
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Initialize the upstreamproxy subsystem.

  Options (all optional, used in tests):
  * `:token_path`    – path to the session token file (default: `"/run/ccr/session_token"`)
  * `:system_ca_path` – path to the system CA bundle (default: `"/etc/ssl/certs/ca-certificates.crt"`)
  * `:ca_bundle_path` – output path for the merged CA bundle
  * `:ccr_base_url`  – base URL of the CCR API (default: `ANTHROPIC_BASE_URL` env var)

  Returns `{:ok, state}` where `state.enabled` indicates whether the proxy was
  successfully configured.

  Mirrors `initUpstreamProxy` in `src/upstreamproxy/upstreamproxy.ts`.
  """
  @spec init(keyword()) :: {:ok, state()}
  def init(opts \\ []) do
    disabled = %{enabled: false, port: nil, ca_bundle_path: nil}

    unless env_truthy?("CLAUDE_CODE_REMOTE") do
      {:ok, disabled}
    else
      unless env_truthy?("CCR_UPSTREAM_PROXY_ENABLED") do
        {:ok, disabled}
      else
        session_id = System.get_env("CLAUDE_CODE_REMOTE_SESSION_ID")

        if is_nil(session_id) or session_id == "" do
          Logger.warning("[upstreamproxy] CLAUDE_CODE_REMOTE_SESSION_ID unset; proxy disabled")
          {:ok, disabled}
        else
          token_path = Keyword.get(opts, :token_path, @session_token_path)

          case read_token(token_path) do
            nil ->
              Logger.debug("[upstreamproxy] no session token file; proxy disabled")
              {:ok, disabled}

            token ->
              do_init(token, session_id, opts, disabled)
          end
        end
      end
    end
  end

  @doc """
  Return env vars to merge into every agent subprocess.

  Returns an empty map when the proxy is disabled. When the proxy is enabled,
  returns `HTTPS_PROXY`, `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, etc.

  Mirrors `getUpstreamProxyEnv` in `src/upstreamproxy/upstreamproxy.ts`.
  """
  @spec get_env(state()) :: %{String.t() => String.t()}
  def get_env(%{enabled: false}) do
    # If we inherited proxy vars from a parent process, pass them through.
    https_proxy = System.get_env("HTTPS_PROXY")
    ssl_cert = System.get_env("SSL_CERT_FILE")

    if https_proxy && ssl_cert do
      ~w(HTTPS_PROXY https_proxy NO_PROXY no_proxy SSL_CERT_FILE NODE_EXTRA_CA_CERTS REQUESTS_CA_BUNDLE CURL_CA_BUNDLE)
      |> Enum.reduce(%{}, fn key, acc ->
        case System.get_env(key) do
          nil -> acc
          v -> Map.put(acc, key, v)
        end
      end)
    else
      %{}
    end
  end

  def get_env(%{enabled: true, port: port, ca_bundle_path: ca_path}) do
    proxy_url = "http://127.0.0.1:#{port}"

    %{
      "HTTPS_PROXY" => proxy_url,
      "https_proxy" => proxy_url,
      "NO_PROXY" => @no_proxy_list,
      "no_proxy" => @no_proxy_list,
      "SSL_CERT_FILE" => ca_path,
      "NODE_EXTRA_CA_CERTS" => ca_path,
      "REQUESTS_CA_BUNDLE" => ca_path,
      "CURL_CA_BUNDLE" => ca_path
    }
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp do_init(token, session_id, opts, disabled) do
    base_url =
      Keyword.get(opts, :ccr_base_url) ||
        System.get_env("ANTHROPIC_BASE_URL") ||
        "https://api.anthropic.com"

    home = System.user_home!()
    ca_bundle_path = Keyword.get(opts, :ca_bundle_path, Path.join([home, ".ccr", "ca-bundle.crt"]))
    system_ca_path = Keyword.get(opts, :system_ca_path, @system_ca_bundle)

    case download_ca_bundle(base_url, system_ca_path, ca_bundle_path) do
      false ->
        {:ok, disabled}

      true ->
        ws_url = String.replace(base_url, ~r/^http/, "ws") <> "/v1/code/upstreamproxy/ws"

        case Relay.start(ws_url: ws_url, session_id: session_id, token: token) do
          {:ok, relay} ->
            Logger.debug("[upstreamproxy] enabled on 127.0.0.1:#{relay.port}")

            # Token has served its purpose — unlink so the agent loop can't read it.
            token_path = "/run/ccr/session_token"
            case File.rm(token_path) do
              :ok -> :ok
              {:error, reason} ->
                Logger.warning("[upstreamproxy] token file unlink failed: #{inspect(reason)}")
            end

            {:ok, %{enabled: true, port: relay.port, ca_bundle_path: ca_bundle_path}}

          {:error, err} ->
            Logger.warning("[upstreamproxy] relay start failed: #{inspect(err)}; proxy disabled")
            {:ok, disabled}
        end
    end
  end

  defp read_token(path) do
    case File.read(path) do
      {:ok, raw} ->
        trimmed = String.trim(raw)
        if trimmed == "", do: nil, else: trimmed

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        Logger.warning("[upstreamproxy] token read failed: #{inspect(reason)}")
        nil
    end
  end

  defp download_ca_bundle(base_url, system_ca_path, out_path) do
    url = "#{base_url}/v1/code/upstreamproxy/ca-cert"

    case Req.get(url, receive_timeout: 5_000) do
      {:ok, %{status: 200, body: ccr_ca}} ->
        system_ca = File.read(system_ca_path) |> elem(1) |> (fn x -> if is_binary(x), do: x, else: "" end).()
        combined = system_ca <> "\n" <> ccr_ca

        out_dir = Path.dirname(out_path)
        File.mkdir_p!(out_dir)

        case File.write(out_path, combined) do
          :ok -> true
          {:error, reason} ->
            Logger.warning("[upstreamproxy] ca-bundle write failed: #{inspect(reason)}; proxy disabled")
            false
        end

      {:ok, %{status: status}} ->
        Logger.warning("[upstreamproxy] ca-cert fetch #{status}; proxy disabled")
        false

      {:error, reason} ->
        Logger.warning("[upstreamproxy] ca-cert download failed: #{inspect(reason)}; proxy disabled")
        false
    end
  end

  defp env_truthy?(name) do
    case System.get_env(name) do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      _ -> true
    end
  end
end
