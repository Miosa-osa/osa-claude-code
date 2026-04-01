defmodule ClaudeCode.Utils.Plugins.ManagedPlugins do
  @moduledoc """
  Plugin names locked by org policy (`policySettings`).

  Mirrors `plugins/managedPlugins.ts`.

  Returns the set of plugin names protected by `managed-settings.json`
  (`policySettings.enabledPlugins`). These plugins cannot be freely
  enabled or disabled by users.
  """

  alias ClaudeCode.Utils.Settings.Settings

  @doc """
  Return the set of plugin names locked by org policy, or `nil` when no
  policy is in effect.

  Only plugin entries of the form `name@marketplace: true | false` are
  considered protected. Legacy array-form entries are ignored.
  """
  @spec get_managed_plugin_names() :: MapSet.t(String.t()) | nil
  def get_managed_plugin_names do
    policy = Settings.get_settings_for_source(:policy_settings) || %{}
    enabled_plugins =
      Map.get(policy, "enabledPlugins") || Map.get(policy, :enabled_plugins)

    if is_nil(enabled_plugins) do
      nil
    else
      names =
        enabled_plugins
        |> Enum.reduce(MapSet.new(), fn {plugin_id, value}, acc ->
          # Only boolean entries with @marketplace suffix are protected
          if is_boolean(value) and String.contains?(to_string(plugin_id), "@") do
            name = plugin_id |> to_string() |> String.split("@") |> hd()
            if name && name != "", do: MapSet.put(acc, name), else: acc
          else
            acc
          end
        end)

      if MapSet.size(names) > 0, do: names, else: nil
    end
  end
end
