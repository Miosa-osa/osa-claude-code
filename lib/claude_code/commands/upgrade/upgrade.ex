defmodule ClaudeCode.Commands.Upgrade do
  @moduledoc """
  Upgrade subscription command — opens the claude.ai upgrade flow so the user
  can move to the Max plan for higher rate limits and more Opus usage.

  Ported from: src/commands/upgrade/

  Availability: claude-ai auth only. Hidden for enterprise accounts and when
  `DISABLE_UPGRADE_COMMAND` is set.
  """

  @upgrade_url "https://claude.ai/upgrade"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "upgrade"
  def description, do: "Upgrade to Max for higher rate limits and more Opus"

  @doc "The command is only available for claude.ai OAuth users who are not on enterprise."
  def enabled? do
    not disabled_by_env?() and
      ClaudeCode.Utils.Auth.detect_auth_type() == :oauth and
      ClaudeCode.Utils.Auth.get_subscription_type() != :enterprise
  end

  defp disabled_by_env? do
    System.get_env("DISABLE_UPGRADE_COMMAND") in ["1", "true", "yes", "on"]
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Open the upgrade URL in the user's default browser.

  Returns `{:ok, message}` describing what happened or `{:error, reason}`.
  """
  @spec run() :: {:ok, String.t()} | {:error, String.t()}
  def run do
    open_browser(@upgrade_url)
  end

  defp open_browser(url) do
    opener =
      cond do
        System.find_executable("xdg-open") -> "xdg-open"
        System.find_executable("open") -> "open"
        System.find_executable("start") -> "start"
        true -> nil
      end

    case opener do
      nil ->
        {:ok, "Visit #{url} to upgrade your subscription."}

      cmd ->
        case System.cmd(cmd, [url], stderr_to_stdout: true) do
          {_, 0} ->
            {:ok, "Opening #{url} in your browser…"}

          _ ->
            {:ok, "Could not open browser automatically. Visit #{url} to upgrade."}
        end
    end
  rescue
    _ -> {:ok, "Visit #{url} to upgrade your subscription."}
  end

  @doc "The upgrade URL."
  def upgrade_url, do: @upgrade_url
end
