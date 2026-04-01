defmodule ClaudeCode.Commands.InstallSlackApp do
  @moduledoc """
  /install-slack-app command — open the Slack Marketplace listing for
  the Claude for Slack app.

  Ported from: src/commands/install-slack-app/install-slack-app.ts

  Opens the Slack Marketplace URL in the default browser, increments a
  counter in global config so we can measure click-through rates, and
  returns a confirmation message. If the browser cannot be opened the
  URL is printed directly so the user can copy-paste it.
  """

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Utils.Config

  @slack_app_url "https://slack.com/marketplace/A08SF47R6P4-claude"

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Handle the /install-slack-app command.

  Returns `{:ok, message}`.
  """
  @spec call() :: {:ok, String.t()}
  def call do
    Analytics.log_event("tengu_install_slack_app_clicked", %{})

    # Increment the install-click counter
    Config.save_global(fn current ->
      Map.update(current, :slack_app_install_count, 1, &(&1 + 1))
    end)

    if open_browser(@slack_app_url) do
      {:ok, "Opening Slack app installation page in browser\u2026"}
    else
      {:ok, "Couldn't open browser. Visit: #{@slack_app_url}"}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  # Try to open the URL in the default browser. Returns true on success.
  defp open_browser(url) do
    cmd =
      case :os.type() do
        {:win32, _} -> {"cmd", ["/c", "start", url]}
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
      end

    case cmd do
      {bin, args} ->
        case System.cmd(bin, args, stderr_to_stdout: true) do
          {_, 0} -> true
          _ -> false
        end
    end
  rescue
    _ -> false
  end
end
