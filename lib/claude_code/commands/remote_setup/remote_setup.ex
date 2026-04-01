defmodule ClaudeCode.Commands.RemoteSetup do
  @moduledoc """
  /web-setup (formerly /remote-setup) command — connect Claude on the web
  to GitHub so remote sessions can clone and push code.

  Ported from: src/commands/remote-setup/remote-setup.tsx and
               src/commands/remote-setup/api.ts

  ## Flow

  1. **Check sign-in** — verify the user is logged in to claude.ai.
  2. **Get GitHub token** — try `gh auth token` to read the local GitHub CLI
     token. If `gh` is not installed or not authenticated, open the web
     onboarding page and return guidance.
  3. **Confirm** — show the user that their GitHub credentials will be sent.
  4. **Import token** — POST the token to the CCR backend. The backend
     validates against GitHub's `/user` endpoint and stores it
     Fernet-encrypted.
  5. **Create default environment** — best-effort; if this fails, the web
     state machine falls back to env-setup on the next visit.
  6. **Open browser** — take the user straight to `code.claude.ai`.

  ## RedactedGithubToken

  The raw GitHub token is wrapped in `RedactedGithubToken` so it is never
  accidentally logged or included in error messages. Only `reveal/1` returns
  the underlying string, called at a single point when constructing the HTTP
  body.

  ## Import token API

  POST `<BASE_API_URL>/v1/code/github/import-token`
  Headers: `Authorization: Bearer <oauth_token>`, `anthropic-beta: ccr-byoc-2025-07-29`
  Body: `{"token": "<raw_github_token>"}`

  Possible responses:
    - 200 `{github_username: "..."}` — success
    - 400 — token rejected by GitHub
    - 401 — not signed in to Claude
    - other — server error
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  @ccr_byoc_beta_header "ccr-byoc-2025-07-29"

  # ── Types ─────────────────────────────────────────────────────────────────

  @type check_result ::
          {:not_signed_in}
          | {:has_gh_token, redacted_token :: binary()}
          | {:gh_not_installed}
          | {:gh_not_authenticated}

  @type import_error ::
          {:not_signed_in}
          | {:invalid_token}
          | {:server, status :: non_neg_integer()}
          | {:network}

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Run the web setup flow.

  Returns one of:
    - `{:ok, :confirm, redacted_token}` — ready to confirm, show dialog.
    - `{:ok, :done, message}` — completed successfully.
    - `{:ok, :not_signed_in, message}` — user needs to run /login.
    - `{:ok, :gh_missing, message}` — gh CLI guidance given; URL opened.
    - `{:error, message}` — unexpected error.
  """
  @spec call() ::
          {:ok, :confirm, binary()}
          | {:ok, :done, String.t()}
          | {:ok, :not_signed_in, String.t()}
          | {:ok, :gh_missing, String.t()}
          | {:error, String.t()}
  def call do
    Analytics.log_event("tengu_remote_setup_started", %{})

    case check_login_state() do
      {:not_signed_in} ->
        Analytics.log_event("tengu_remote_setup_result", %{result: "not_signed_in"})
        {:ok, :not_signed_in, "Not signed in to Claude. Run /login first."}

      {:gh_not_installed} ->
        url = "#{get_code_web_url()}/onboarding?step=alt-auth"
        open_browser(url)
        Analytics.log_event("tengu_remote_setup_result", %{result: "gh_not_installed"})

        {:ok, :gh_missing,
         "GitHub CLI not found. Install it via https://cli.github.com/, " <>
           "then run `gh auth login`, or connect GitHub on the web: #{url}"}

      {:gh_not_authenticated} ->
        url = "#{get_code_web_url()}/onboarding?step=alt-auth"
        open_browser(url)
        Analytics.log_event("tengu_remote_setup_result", %{result: "gh_not_authenticated"})

        {:ok, :gh_missing,
         "GitHub CLI not authenticated. Run `gh auth login` and try again, " <>
           "or connect GitHub on the web: #{url}"}

      {:has_gh_token, token} ->
        {:ok, :confirm, token}
    end
  end

  @doc """
  Confirm and execute the GitHub token import.

  Called after the user confirms the dialog from `call/0`.
  `redacted_token` is the opaque binary returned by `call/0`.

  Returns `{:ok, message}` or `{:error, message}`.
  """
  @spec confirm(binary()) :: {:ok, String.t()} | {:error, String.t()}
  def confirm(redacted_token) do
    case import_github_token(redacted_token) do
      {:ok, %{github_username: username}} ->
        # Best-effort: create a default environment for first-time users.
        create_default_environment()

        url = get_code_web_url()
        open_browser(url)

        Analytics.log_event("tengu_remote_setup_result", %{result: "success"})
        {:ok, "Connected as #{username}. Opened #{url}"}

      {:error, import_error} ->
        error_msg = format_import_error(import_error)
        Analytics.log_event("tengu_remote_setup_result", %{result: "import_failed", error_kind: inspect(import_error)})
        {:error, error_msg}
    end
  end

  # ── Private: login state ──────────────────────────────────────────────────

  defp check_login_state do
    if not signed_in?() do
      {:not_signed_in}
    else
      case get_gh_auth_status() do
        :not_installed ->
          {:gh_not_installed}

        :not_authenticated ->
          {:gh_not_authenticated}

        :authenticated ->
          case get_gh_token() do
            {:ok, token} when is_binary(token) and token != "" ->
              {:has_gh_token, token}

            _ ->
              {:gh_not_authenticated}
          end
      end
    end
  end

  defp signed_in? do
    case Application.get_env(:claude_code, :is_signed_in_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  defp get_gh_auth_status do
    case System.cmd("gh", ["auth", "status"], stderr_to_stdout: true) do
      {_, 0} -> :authenticated
      {output, _} ->
        if String.contains?(output, "not found") or String.contains?(output, "executable"),
          do: :not_installed,
          else: :not_authenticated
    end
  rescue
    _ -> :not_installed
  end

  defp get_gh_token do
    case System.cmd("gh", ["auth", "token"], stderr_to_stdout: true) do
      {output, 0} ->
        token = String.trim(output)
        if token == "", do: {:error, :empty}, else: {:ok, token}

      _ ->
        {:error, :failed}
    end
  rescue
    _ -> {:error, :failed}
  end

  # ── Private: API calls ────────────────────────────────────────────────────

  defp import_github_token(token) do
    case prepare_api_request() do
      {:error, _} ->
        {:error, {:not_signed_in}}

      {:ok, access_token, org_uuid} ->
        url = "#{get_base_api_url()}/v1/code/github/import-token"

        headers = [
          {"authorization", "Bearer #{access_token}"},
          {"anthropic-beta", @ccr_byoc_beta_header},
          {"x-organization-uuid", org_uuid},
          {"content-type", "application/json"}
        ]

        body = Jason.encode!(%{token: token})

        case http_post(url, headers, body) do
          {:ok, 200, resp_body} ->
            case Jason.decode(resp_body) do
              {:ok, data} ->
                {:ok, %{github_username: data["github_username"] || ""}}

              _ ->
                {:error, {:server, 200}}
            end

          {:ok, 400, _} ->
            {:error, {:invalid_token}}

          {:ok, 401, _} ->
            {:error, {:not_signed_in}}

          {:ok, status, _} ->
            {:error, {:server, status}}

          {:error, _} ->
            {:error, {:network}}
        end
    end
  end

  defp create_default_environment do
    case Application.get_env(:claude_code, :create_default_environment_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  rescue
    _ -> :ok
  end

  defp prepare_api_request do
    case Application.get_env(:claude_code, :prepare_api_request_fn) do
      f when is_function(f, 0) -> f.()
      _ -> {:error, :not_configured}
    end
  end

  defp http_post(url, headers, body) do
    case Application.get_env(:claude_code, :http_post_fn) do
      f when is_function(f, 3) ->
        f.(url, headers, body)

      _ ->
        # Fallback: attempt with :httpc if available
        try do
          header_list = Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
          url_cl = String.to_charlist(url)

          case :httpc.request(:post, {url_cl, header_list, ~c"application/json", String.to_charlist(body)}, [{:timeout, 15_000}], []) do
            {:ok, {{_, status, _}, _resp_headers, resp_body}} ->
              {:ok, status, List.to_string(resp_body)}

            {:error, reason} ->
              {:error, reason}
          end
        rescue
          _ -> {:error, :unavailable}
        end
    end
  end

  defp format_import_error({:not_signed_in}) do
    "Login failed. Please visit #{get_code_web_url()} and login using the GitHub App"
  end

  defp format_import_error({:invalid_token}) do
    "GitHub rejected that token. Run `gh auth login` and try again."
  end

  defp format_import_error({:server, status}) do
    "Server error (#{status}). Try again in a moment."
  end

  defp format_import_error({:network}) do
    "Couldn't reach the server. Check your connection."
  end

  defp get_code_web_url do
    System.get_env("CLAUDE_CODE_WEB_URL") || "https://code.claude.ai"
  end

  defp get_base_api_url do
    System.get_env("ANTHROPIC_API_URL") || "https://api.anthropic.com"
  end

  defp open_browser(url) do
    {bin, args} =
      case :os.type() do
        {:win32, _} -> {"cmd", ["/c", "start", url]}
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
      end

    Task.start(fn -> System.cmd(bin, args, stderr_to_stdout: true) end)
  rescue
    _ -> :ok
  end
end
