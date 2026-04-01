defmodule ClaudeCode.Utils.Settings.ApplySettingsChange do
  @moduledoc """
  Apply a settings change to application state.

  Mirrors `applySettingsChange.ts`.

  Re-reads settings from disk, reloads permissions and hooks configuration,
  and broadcasts the new state.  Used by both the interactive path (UI state
  manager) and the headless/SDK path (direct subscriber) so that
  managed-settings / policy changes are fully applied in both modes.

  The settings cache is reset by the notifier (`ChangeDetector.fan_out/2`)
  **before** listeners are invoked, so `get_initial_settings/0` here always
  reads fresh disk state.
  """

  require Logger

  alias ClaudeCode.Utils.Settings.Settings

  @doc """
  Apply a settings change originated from `source`.

  `apply_fn` receives `{:settings_changed, new_settings, updated_rules}` and
  is responsible for updating any state it manages.  The function is called
  synchronously in the calling process.

  Side-effects (clearing auth caches, applying env vars, etc.) should be
  handled by observers of `settings` changes downstream — not here.
  """
  @spec apply_settings_change(Constants.setting_source(), (map() -> any())) :: :ok
  def apply_settings_change(source, apply_fn) when is_function(apply_fn, 1) do
    new_settings = Settings.get_initial_settings()
    Logger.debug("Settings changed from #{source}, updating state")

    updated_rules = load_all_permission_rules_from_disk()
    update_hooks_config_snapshot()

    apply_fn.(%{
      source: source,
      settings: new_settings,
      permission_rules: updated_rules
    })

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers — call into the permission and hooks subsystems
  # ---------------------------------------------------------------------------

  defp load_all_permission_rules_from_disk do
    if function_exported?(ClaudeCode.Utils.Permissions.PermissionsLoader, :load_all_permission_rules_from_disk, 0) do
      ClaudeCode.Utils.Permissions.PermissionsLoader.load_all_permission_rules_from_disk()
    else
      []
    end
  end

  defp update_hooks_config_snapshot do
    if function_exported?(ClaudeCode.Utils.Hooks.HooksConfigSnapshot, :update_hooks_config_snapshot, 0) do
      ClaudeCode.Utils.Hooks.HooksConfigSnapshot.update_hooks_config_snapshot()
    end
  end
end
