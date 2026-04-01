defmodule ClaudeCode.Commands.ReloadPlugins do
  @moduledoc """
  /reload-plugins command — reload all active plugins and report counts.

  Ported from: src/commands/reload-plugins/reload-plugins.ts

  ## What this does

  1. In remote (CCR) mode with the DOWNLOAD_USER_SETTINGS flag on, re-pulls
     user settings from the upstream server before the cache sweep so that
     any `enabledPlugins` / `extraKnownMarketplaces` changes pushed from the
     local CLI (via settingsSync) are picked up immediately.

  2. Calls `refreshActivePlugins/1` from `ClaudeCode.Services.Plugins` to
     re-scan installed plugin directories and rebuild all plugin state:
     commands, skills, agents, hooks, MCP servers, LSP servers.

  3. Returns a human-readable summary line of the form:
     `Reloaded: N plugin(s) · M skill(s) · …`
     with an error hint appended if any plugins failed to load.

  ## Policy

  Managed settings are intentionally NOT re-fetched here. They are polled
  hourly by the settings-sync background process and are eventually
  consistent. Only user settings (which may have been pushed from the local
  CLI) are re-pulled.
  """

  require Logger

  alias ClaudeCode.Services.Plugins
  alias ClaudeCode.State.Store

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Reload active plugins. Returns `{:ok, summary_message}`.
  """
  @spec call() :: {:ok, String.t()}
  def call do
    maybe_redownload_user_settings()

    set_app_state_fn = fn updater ->
      Store.update(updater)
    end

    result = Plugins.refresh_active_plugins(set_app_state_fn)

    summary = build_summary(result)
    {:ok, summary}
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp maybe_redownload_user_settings do
    download_enabled? = Application.get_env(:claude_code, :download_user_settings_enabled, false)
    remote_mode? = is_remote_mode?()

    if download_enabled? and remote_mode? do
      case redownload_user_settings() do
        {:ok, :applied} ->
          notify_settings_change("userSettings")

        _ ->
          :ok
      end
    end
  end

  defp is_remote_mode? do
    System.get_env("CLAUDE_CODE_REMOTE") in ["1", "true"] or
      Application.get_env(:claude_code, :remote_mode, false)
  end

  defp redownload_user_settings do
    case Application.get_env(:claude_code, :redownload_user_settings_fn) do
      f when is_function(f, 0) -> f.()
      _ -> {:ok, :skipped}
    end
  end

  defp notify_settings_change(source) do
    case Application.get_env(:claude_code, :settings_change_notify_fn) do
      f when is_function(f, 1) -> f.(source)
      _ -> :ok
    end
  end

  defp build_summary(result) do
    parts = [
      format_count(result[:enabled_count] || 0, "plugin"),
      format_count(result[:command_count] || 0, "skill"),
      format_count(result[:agent_count] || 0, "agent"),
      format_count(result[:hook_count] || 0, "hook"),
      format_count(result[:mcp_count] || 0, "plugin MCP server"),
      format_count(result[:lsp_count] || 0, "plugin LSP server")
    ]

    msg = "Reloaded: #{Enum.join(parts, " · ")}"

    error_count = result[:error_count] || 0

    if error_count > 0 do
      msg <> "\n#{format_count(error_count, "error")} during load. Run /doctor for details."
    else
      msg
    end
  end

  defp format_count(count, noun) do
    "#{count} #{pluralize(count, noun)}"
  end

  # Simple English pluralisation: append "s" unless the noun already ends with
  # "s", "sh", or "server" (which gets "s"). The TS source used a `plural()`
  # utility with the same add-"s" rule.
  defp pluralize(1, noun), do: noun
  defp pluralize(_, noun), do: noun <> "s"
end
