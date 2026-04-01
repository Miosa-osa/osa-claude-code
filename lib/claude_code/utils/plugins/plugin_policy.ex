defmodule ClaudeCode.Utils.Plugins.PluginPolicy do
  @moduledoc """
  Plugin policy checks backed by managed settings (`policySettings`).

  Mirrors `plugins/pluginPolicy.ts`.

  A leaf module (only imports settings) to avoid circular dependencies —
  `MarketplaceHelpers` imports `MarketplaceManager` which transitively
  reaches most of the plugin subsystem.

  Policy-blocked plugins cannot be installed or enabled by the user at any
  scope.
  """

  alias ClaudeCode.Utils.Settings.Settings

  @doc """
  Return `true` if `plugin_id` is force-disabled by org policy
  (`managed-settings.json` → `enabledPlugins: { "plugin@mkt": false }`).

  Used as the single source of truth for policy blocking across:
  - The install chokepoint
  - The enable operation
  - UI filters
  """
  @spec plugin_blocked_by_policy?(String.t()) :: boolean()
  def plugin_blocked_by_policy?(plugin_id) when is_binary(plugin_id) do
    policy = Settings.get_settings_for_source(:policy_settings) || %{}
    enabled_plugins =
      Map.get(policy, "enabledPlugins") || Map.get(policy, :enabled_plugins) || %{}

    Map.get(enabled_plugins, plugin_id) == false or
      Map.get(enabled_plugins, String.to_atom(plugin_id)) == false
  end
end
