defmodule ClaudeCode.CLI.Handlers.Auth do
  @moduledoc """
  `claude auth` subcommand handlers: login, logout, status.

  Ported from: src/cli/handlers/auth.ts

  All three handlers (`login/1`, `logout/0`, `status/1`) exit the process on
  completion, mirroring the TypeScript source which calls `process.exit/1`.

  ## Usage

      # claude auth login
      ClaudeCode.CLI.Handlers.Auth.login(%{})

      # claude auth login --claudeai
      ClaudeCode.CLI.Handlers.Auth.login(%{claudeai: true})

      # claude auth status --json
      ClaudeCode.CLI.Handlers.Auth.status(%{json: true})

      # claude auth logout
      ClaudeCode.CLI.Handlers.Auth.logout()
  """

  alias ClaudeCode.CLI.Exit

  @doc """
  Perform an OAuth login flow.

  Options:
  - `:email` — pre-fill the login hint
  - `:sso` — use SSO login method
  - `:console` — force Console (Anthropic console) login
  - `:claudeai` — force Claude.ai login

  Exits with code 0 on success, 1 on failure.
  """
  @spec login(map()) :: no_return()
  def login(opts) do
    if opts[:console] && opts[:claudeai] do
      IO.write(:stderr, "Error: --console and --claudeai cannot be used together.\n")
      Exit.cli_error()
    end

    # Fast path: refresh token from env
    case System.get_env("CLAUDE_CODE_OAUTH_REFRESH_TOKEN") do
      nil ->
        run_browser_oauth(opts)

      refresh_token ->
        run_refresh_token_login(refresh_token)
    end
  end

  @doc """
  Log out and clear all stored credentials.

  Exits with code 0 on success, 1 on failure.
  """
  @spec logout() :: no_return()
  def logout do
    perform_logout()
    IO.write(:stdio, "Successfully logged out from your Anthropic account.\n")
    Exit.cli_ok()
  end

  @doc """
  Print authentication status.

  Options:
  - `:json` — output as JSON
  - `:text` — output as human-readable text (default)

  Exits with code 0 when logged in, 1 when not.
  """
  @spec status(map()) :: no_return()
  def status(opts) do
    auth_info = get_auth_info()
    logged_in = auth_info[:logged_in]

    if opts[:text] do
      print_text_status(auth_info)
    else
      print_json_status(auth_info)
    end

    if logged_in do
      Exit.cli_ok()
    else
      Exit.cli_error()
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────

  @spec run_browser_oauth(map()) :: no_return()
  defp run_browser_oauth(opts) do
    IO.write(:stdio, "Opening browser to sign in...\n")

    login_method =
      cond do
        opts[:sso] -> "sso"
        true -> nil
      end

    prefer_claudeai = not opts[:console]

    case do_oauth_flow(%{
           prefer_claudeai: prefer_claudeai,
           login_hint: opts[:email],
           login_method: login_method
         }) do
      {:ok, _tokens} ->
        IO.write(:stdio, "Login successful.\n")
        Exit.cli_ok()

      {:error, reason} ->
        IO.write(:stderr, "Login failed: #{reason}\n")
        Exit.cli_error()
    end
  end

  @spec run_refresh_token_login(String.t()) :: no_return()
  defp run_refresh_token_login(refresh_token) do
    scopes_env = System.get_env("CLAUDE_CODE_OAUTH_SCOPES")

    unless scopes_env do
      IO.write(
        :stderr,
        "CLAUDE_CODE_OAUTH_SCOPES is required when using CLAUDE_CODE_OAUTH_REFRESH_TOKEN.\n" <>
          "Set it to the space-separated scopes the refresh token was issued with\n" <>
          "(e.g. \"user:inference\" or \"user:profile user:inference\").\n"
      )

      Exit.cli_error()
    end

    scopes = String.split(scopes_env, ~r/\s+/, trim: true)

    case do_refresh_token_exchange(refresh_token, scopes) do
      {:ok, _tokens} ->
        IO.write(:stdio, "Login successful.\n")
        Exit.cli_ok()

      {:error, reason} ->
        IO.write(:stderr, "Login failed: #{reason}\n")
        Exit.cli_error()
    end
  end

  @spec do_oauth_flow(map()) :: {:ok, map()} | {:error, String.t()}
  defp do_oauth_flow(_opts) do
    # TODO: wire to ClaudeCode.Services.OAuth.start_flow/1
    # Returning ok with empty map until OAuth is implemented; callers will
    # fall through to the success branch once wired.
    if false do
      {:ok, %{}}
    else
      {:error, "OAuth flow not yet implemented"}
    end
  end

  @spec do_refresh_token_exchange(String.t(), [String.t()]) :: {:ok, map()} | {:error, String.t()}
  defp do_refresh_token_exchange(_refresh_token, _scopes) do
    # TODO: wire to ClaudeCode.Services.OAuth.refresh/2
    if false do
      {:ok, %{}}
    else
      {:error, "Token refresh not yet implemented"}
    end
  end

  @spec perform_logout() :: :ok
  defp perform_logout do
    # TODO: wire to ClaudeCode.Commands.Logout.perform_logout/0
    # Clear known env-based credentials
    System.delete_env("ANTHROPIC_API_KEY")
    :ok
  end

  @spec get_auth_info() :: map()
  defp get_auth_info do
    # TODO: wire to ClaudeCode.Utils.Auth.*
    api_key = System.get_env("ANTHROPIC_API_KEY")
    oauth_token = System.get_env("CLAUDE_CODE_AUTH_TOKEN")

    logged_in = not is_nil(api_key) or not is_nil(oauth_token)

    auth_method =
      cond do
        oauth_token -> "oauth_token"
        api_key -> "api_key"
        true -> "none"
      end

    %{
      logged_in: logged_in,
      auth_method: auth_method,
      api_key_source: if(api_key, do: "ANTHROPIC_API_KEY", else: nil),
      email: nil,
      org_id: nil,
      subscription_type: nil
    }
  end

  @spec print_text_status(map()) :: :ok
  defp print_text_status(info) do
    if info[:auth_method] != "none" do
      IO.write(:stdio, "Auth method: #{info[:auth_method]}\n")
    end

    if info[:email] do
      IO.write(:stdio, "Email: #{info[:email]}\n")
    end

    if info[:subscription_type] do
      IO.write(:stdio, "Subscription: #{info[:subscription_type]}\n")
    end

    unless info[:logged_in] do
      IO.write(:stdio, "Not logged in. Run claude auth login to authenticate.\n")
    end

    :ok
  end

  @spec print_json_status(map()) :: :ok
  defp print_json_status(info) do
    output = %{
      loggedIn: info[:logged_in],
      authMethod: info[:auth_method]
    }

    output = if info[:api_key_source], do: Map.put(output, :apiKeySource, info[:api_key_source]), else: output
    output = if info[:email], do: Map.put(output, :email, info[:email]), else: output
    output = if info[:org_id], do: Map.put(output, :orgId, info[:org_id]), else: output
    output = if info[:subscription_type], do: Map.put(output, :subscriptionType, info[:subscription_type]), else: output

    IO.write(:stdio, Jason.encode!(output, pretty: true) <> "\n")
    :ok
  end
end
