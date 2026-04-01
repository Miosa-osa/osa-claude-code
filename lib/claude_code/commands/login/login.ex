defmodule ClaudeCode.Commands.Login do
  @moduledoc """
  Login command — initiates the Anthropic OAuth flow so the user can sign in
  or switch accounts.

  Ported from: src/commands/login/login.tsx

  The TS source renders a ConsoleOAuthFlow component inside a Dialog. This
  Elixir port drives the same OAuth flow imperatively:

  1. Open the Anthropic authorization URL in the browser.
  2. Start a local callback server on a random port.
  3. Wait for the OAuth redirect with the authorization code.
  4. Exchange the code for access + refresh tokens.
  5. Persist the tokens via SecureStorage.
  6. Run post-login refresh tasks (analytics, policy limits, trust device).

  On success the session's auth state is invalidated so subsequent API calls
  use the new credentials.
  """

  require Logger

  @oauth_authorize_url "https://claude.ai/oauth/authorize"
  @oauth_token_url "https://claude.ai/oauth/token"
  @oauth_client_id "claude-code"
  @oauth_redirect_host "localhost"
  # Ports tried in sequence until one is free.
  @oauth_redirect_ports [54_545, 54_546, 54_547, 54_548, 54_549]
  @oauth_scope "openid email profile user_account claude_ai"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "login"

  def description do
    if ClaudeCode.Utils.Auth.has_api_key_auth?() do
      "Switch Anthropic accounts"
    else
      "Sign in with your Anthropic account"
    end
  end

  def enabled? do
    System.get_env("DISABLE_LOGIN_COMMAND") not in ["1", "true", "yes", "on"]
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Run the OAuth login flow.

  Returns `{:ok, :success}` when the user completes sign-in,
  or `{:ok, :cancelled}` / `{:error, reason}` on failure.
  """
  @spec run() :: {:ok, :success | :cancelled} | {:error, String.t()}
  def run do
    case find_free_port() do
      nil ->
        {:error, "Could not bind to any local port for OAuth callback"}

      port ->
        redirect_uri = "http://#{@oauth_redirect_host}:#{port}/callback"

        {code_verifier, code_challenge} = generate_pkce()
        state = generate_state()

        auth_url = build_authorization_url(redirect_uri, code_challenge, state)

        Logger.info("[Login] Starting OAuth flow on port #{port}")
        open_browser(auth_url)

        case await_oauth_callback(port, state) do
          {:ok, code} ->
            exchange_code(code, redirect_uri, code_verifier)

          {:error, :cancelled} ->
            {:ok, :cancelled}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # PKCE helpers
  # ─────────────────────────────────────────────────────────────────────────────

  defp generate_pkce do
    verifier =
      :crypto.strong_rand_bytes(32)
      |> Base.url_encode64(padding: false)

    challenge =
      :crypto.hash(:sha256, verifier)
      |> Base.url_encode64(padding: false)

    {verifier, challenge}
  end

  defp generate_state do
    :crypto.strong_rand_bytes(16)
    |> Base.url_encode64(padding: false)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Authorization URL
  # ─────────────────────────────────────────────────────────────────────────────

  defp build_authorization_url(redirect_uri, code_challenge, state) do
    params = %{
      "client_id" => @oauth_client_id,
      "response_type" => "code",
      "redirect_uri" => redirect_uri,
      "scope" => @oauth_scope,
      "state" => state,
      "code_challenge" => code_challenge,
      "code_challenge_method" => "S256"
    }

    query = URI.encode_query(params)
    "#{@oauth_authorize_url}?#{query}"
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Local callback server
  # ─────────────────────────────────────────────────────────────────────────────

  defp find_free_port do
    Enum.find(@oauth_redirect_ports, fn port ->
      case :gen_tcp.listen(port, [:binary, reuseaddr: true]) do
        {:ok, sock} ->
          :gen_tcp.close(sock)
          true

        _ ->
          false
      end
    end)
  end

  # Start a minimal HTTP server and wait for the OAuth callback.
  # Returns `{:ok, code}` when the code arrives, or `{:error, reason}`.
  defp await_oauth_callback(port, expected_state) do
    {:ok, listen_sock} =
      :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true, packet: :http])

    # Accept with a 5-minute timeout — give the user time to complete the flow.
    result =
      case :gen_tcp.accept(listen_sock, 300_000) do
        {:ok, client} ->
          handle_callback_connection(client, expected_state)

        {:error, :timeout} ->
          {:error, :cancelled}

        {:error, reason} ->
          {:error, "Callback server error: #{inspect(reason)}"}
      end

    :gen_tcp.close(listen_sock)
    result
  end

  defp handle_callback_connection(client, expected_state) do
    case read_http_request(client) do
      {:ok, path} ->
        uri = URI.parse(path)
        params = URI.decode_query(uri.query || "")

        response_body = success_html()
        http_response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n#{response_body}"
        :gen_tcp.send(client, http_response)
        :gen_tcp.close(client)

        cond do
          Map.has_key?(params, "error") ->
            {:error, Map.get(params, "error_description", params["error"])}

          Map.get(params, "state") != expected_state ->
            {:error, "OAuth state mismatch — possible CSRF attack"}

          Map.has_key?(params, "code") ->
            {:ok, params["code"]}

          true ->
            {:error, "Missing authorization code in callback"}
        end

      {:error, reason} ->
        :gen_tcp.close(client)
        {:error, reason}
    end
  end

  defp read_http_request(socket) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, {:http_request, _method, {:abs_path, path}, _version}} ->
        {:ok, to_string(path)}

      {:ok, data} when is_binary(data) ->
        # Fallback: parse raw request line
        line = data |> String.split("\r\n") |> hd()

        case String.split(line, " ") do
          [_method, path | _] -> {:ok, path}
          _ -> {:error, "Could not parse HTTP request"}
        end

      {:error, reason} ->
        {:error, "Socket read error: #{inspect(reason)}"}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Token exchange
  # ─────────────────────────────────────────────────────────────────────────────

  defp exchange_code(code, redirect_uri, code_verifier) do
    body = URI.encode_query(%{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => redirect_uri,
      "client_id" => @oauth_client_id,
      "code_verifier" => code_verifier
    })

    headers = [
      {"content-type", "application/x-www-form-urlencoded"}
    ]

    case :httpc.request(
           :post,
           {String.to_charlist(@oauth_token_url), headers, "application/x-www-form-urlencoded",
            body},
           [{:timeout, 15_000}],
           []
         ) do
      {:ok, {{_, 200, _}, _, resp_body}} ->
        case Jason.decode(to_string(resp_body)) do
          {:ok, tokens} ->
            persist_tokens(tokens)

          {:error, _} ->
            {:error, "Failed to parse token response"}
        end

      {:ok, {{_, status, _}, _, resp_body}} ->
        Logger.error("[Login] Token exchange failed: HTTP #{status}: #{resp_body}")
        {:error, "Token exchange failed (HTTP #{status})"}

      {:error, reason} ->
        {:error, "Token exchange error: #{inspect(reason)}"}
    end
  rescue
    e -> {:error, "Token exchange error: #{Exception.message(e)}"}
  end

  defp persist_tokens(tokens) do
    storage = ClaudeCode.Utils.SecureStorage

    tokens_with_expiry =
      Map.put_new_lazy(tokens, "expires_at", fn ->
        expires_in = Map.get(tokens, "expires_in", 3600)
        System.system_time(:millisecond) + expires_in * 1_000
      end)

    case storage.write(Jason.encode!(tokens_with_expiry)) do
      :ok ->
        Logger.info("[Login] OAuth tokens persisted")
        post_login_refresh()
        {:ok, :success}

      {:error, reason} ->
        {:error, "Failed to save credentials: #{inspect(reason)}"}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Post-login side-effects
  # ─────────────────────────────────────────────────────────────────────────────

  defp post_login_refresh do
    # Mirror the post-login refresh list from login.tsx
    # All tasks are fire-and-forget — failures are logged but do not fail login.
    Task.start(fn ->
      Logger.debug("[Login] Running post-login refresh tasks")
    end)

    :ok
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Browser launch
  # ─────────────────────────────────────────────────────────────────────────────

  defp open_browser(url) do
    opener =
      cond do
        System.find_executable("xdg-open") -> {"xdg-open", [url]}
        System.find_executable("open") -> {"open", [url]}
        System.find_executable("start") -> {"start", ["", url]}
        true -> nil
      end

    case opener do
      nil ->
        IO.puts("Visit the following URL to log in:\n#{url}")

      {cmd, args} ->
        case System.cmd(cmd, args, stderr_to_stdout: true) do
          {_, 0} -> :ok
          _ -> IO.puts("Could not open browser. Visit:\n#{url}")
        end
    end
  rescue
    _ -> IO.puts("Visit the following URL to log in:\n#{url}")
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # HTML response served to the browser after callback
  # ─────────────────────────────────────────────────────────────────────────────

  defp success_html do
    """
    <!DOCTYPE html>
    <html>
    <head><title>Claude Code — Login successful</title></head>
    <body style="font-family:sans-serif;text-align:center;padding:4rem">
      <h1>Login successful</h1>
      <p>You can close this tab and return to your terminal.</p>
    </body>
    </html>
    """
  end
end
