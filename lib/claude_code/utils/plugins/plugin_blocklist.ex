defmodule ClaudeCode.Utils.Plugins.PluginBlocklist do
  @moduledoc """
  Plugin delisting detection and auto-uninstall.

  Mirrors `plugins/pluginBlocklist.ts`.

  Compares installed plugins against marketplace manifests to find plugins
  that have been removed (delisted), auto-uninstalls them from user-controllable
  scopes, and records them as flagged.

  The `force_remove_deleted_plugins` flag in the marketplace manifest controls
  whether delisting enforcement is active for that marketplace.
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginFlagging

  @doc """
  Detect plugins installed from a marketplace that are no longer listed there.

  Returns a list of delisted plugin IDs in `"name@marketplace"` format.
  """
  @spec detect_delisted_plugins(map(), map(), String.t()) :: [String.t()]
  def detect_delisted_plugins(installed_plugins, marketplace, marketplace_name) do
    plugins = Map.get(marketplace, "plugins") || Map.get(marketplace, :plugins) || []
    marketplace_plugin_names =
      MapSet.new(plugins, fn p -> p["name"] || p[:name] end)

    suffix = "@#{marketplace_name}"

    installed_plugins
    |> Map.get("plugins", %{})
    |> Map.keys()
    |> Enum.filter(fn plugin_id ->
      if String.ends_with?(plugin_id, suffix) do
        plugin_name = String.slice(plugin_id, 0, byte_size(plugin_id) - byte_size(suffix))
        not MapSet.member?(marketplace_plugin_names, plugin_name)
      else
        false
      end
    end)
  end

  @doc """
  Detect delisted plugins across all marketplaces, auto-uninstall them,
  and record them as flagged.

  Returns a list of newly flagged plugin IDs.
  """
  @spec detect_and_uninstall_delisted_plugins() :: [String.t()]
  def detect_and_uninstall_delisted_plugins do
    PluginFlagging.load_flagged_plugins()

    installed_plugins = load_installed_plugins_v2()
    already_flagged = PluginFlagging.get_flagged_plugins()
    already_flagged_ids = MapSet.new(already_flagged, & &1["pluginId"])

    known_marketplaces = load_known_marketplaces_config_safe()
    newly_flagged = []

    Enum.reduce(Map.keys(known_marketplaces), newly_flagged, fn marketplace_name, acc ->
      case get_marketplace(marketplace_name) do
        {:ok, marketplace} ->
          force_remove =
            Map.get(marketplace, "forceRemoveDeletedPlugins") ||
              Map.get(marketplace, :force_remove_deleted_plugins) || false

          if not force_remove do
            acc
          else
            delisted = detect_delisted_plugins(installed_plugins, marketplace, marketplace_name)

            Enum.reduce(delisted, acc, fn plugin_id, inner_acc ->
              if MapSet.member?(already_flagged_ids, plugin_id) do
                inner_acc
              else
                installations =
                  get_in(installed_plugins, ["plugins", plugin_id]) || []

                has_user_install =
                  Enum.any?(installations, fn i ->
                    scope = i["scope"] || i[:scope]
                    scope in ["user", "project", "local"]
                  end)

                if not has_user_install do
                  inner_acc
                else
                  # Auto-uninstall from all user-controllable scopes
                  Enum.each(installations, fn installation ->
                    scope = installation["scope"] || installation[:scope]

                    if scope in ["user", "project", "local"] do
                      case uninstall_plugin_op(plugin_id, scope) do
                        :ok ->
                          Logger.debug("Auto-uninstalled delisted plugin #{plugin_id} from #{scope}")

                        {:error, reason} ->
                          Logger.warning(
                            "Failed to auto-uninstall delisted plugin #{plugin_id} from #{scope}: #{inspect(reason)}"
                          )
                      end
                    end
                  end)

                  PluginFlagging.add_flagged_plugin(plugin_id)
                  inner_acc ++ [plugin_id]
                end
              end
            end)
          end

        {:error, reason} ->
          Logger.warning(
            "Failed to check for delisted plugins in \"#{marketplace_name}\": #{inspect(reason)}"
          )
          acc
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Bridge helpers
  # ---------------------------------------------------------------------------

  defp load_installed_plugins_v2 do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.InstalledPluginsManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.InstalledPluginsManager,
           :load_installed_plugins_v2,
           0
         ) do
      ClaudeCode.Utils.Plugins.InstalledPluginsManager.load_installed_plugins_v2()
    else
      %{"plugins" => %{}}
    end
  end

  defp load_known_marketplaces_config_safe do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.MarketplaceManager,
           :load_known_marketplaces_config_safe,
           0
         ) do
      case ClaudeCode.Utils.Plugins.MarketplaceManager.load_known_marketplaces_config_safe() do
        map when is_map(map) -> map
        _ -> %{}
      end
    else
      %{}
    end
  end

  defp get_marketplace(marketplace_name) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.MarketplaceManager,
           :get_marketplace,
           1
         ) do
      ClaudeCode.Utils.Plugins.MarketplaceManager.get_marketplace(marketplace_name)
    else
      {:error, :not_available}
    end
  end

  defp uninstall_plugin_op(plugin_id, scope) do
    if Code.ensure_loaded?(ClaudeCode.Services.Plugins.PluginOperations) and
         function_exported?(
           ClaudeCode.Services.Plugins.PluginOperations,
           :uninstall_plugin_op,
           2
         ) do
      ClaudeCode.Services.Plugins.PluginOperations.uninstall_plugin_op(plugin_id, scope)
    else
      {:error, :not_available}
    end
  end
end
