defmodule ClaudeCode.Utils.Plugins.PluginAutoupdate do
  @moduledoc """
  Background plugin autoupdate functionality.

  Mirrors `plugins/pluginAutoupdate.ts`.

  At startup this module:
  1. Identifies marketplaces with `autoUpdate` enabled
  2. Refreshes (git-pulls) those marketplaces
  3. Checks all installed plugins from those marketplaces and updates them

  Updates are non-in-place (disk-only); a session restart is required to
  pick up new plugin versions.

  ## Callback pattern

  Because updates run in the background, callers register a callback via
  `on_plugins_auto_updated/1`. If updates finish before the callback is
  registered, the notification is queued in a `persistent_term` and
  delivered when `on_plugins_auto_updated/1` is first called.
  """

  require Logger

  @callback_key :cc_plugin_autoupdate_callback
  @pending_notification_key :cc_plugin_autoupdate_pending

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Register a callback to be notified when plugins are auto-updated.

  If plugins were already updated before registration, the callback is
  invoked immediately with the pending list.

  Returns a zero-arity deregister function.
  """
  @spec on_plugins_auto_updated(fun()) :: fun()
  def on_plugins_auto_updated(callback) when is_function(callback, 1) do
    :persistent_term.put(@callback_key, callback)

    pending = :persistent_term.get(@pending_notification_key, nil)
    if pending && pending != [] do
      callback.(pending)
      :persistent_term.erase(@pending_notification_key)
    end

    fn -> :persistent_term.erase(@callback_key) end
  end

  @doc """
  Returns plugin names that have pending updates (disk-only, not yet active).
  """
  @spec get_auto_updated_plugin_names() :: [String.t()]
  def get_auto_updated_plugin_names do
    if has_pending_updates?() do
      get_pending_updates_details()
      |> Enum.map(fn d ->
        plugin_id = d["pluginId"] || d[:plugin_id] || ""
        parse_plugin_name(plugin_id)
      end)
    else
      []
    end
  end

  @doc """
  Update all project-relevant installed plugins from the given marketplace names.

  Returns the plugin IDs that were actually updated (not already up-to-date).
  """
  @spec update_plugins_for_marketplaces(MapSet.t()) :: [String.t()]
  def update_plugins_for_marketplaces(marketplace_names) do
    installed_plugins = load_installed_plugins_from_disk()
    plugin_ids = Map.keys(Map.get(installed_plugins, "plugins", %{}))

    if plugin_ids == [] do
      []
    else
      tasks =
        Enum.map(plugin_ids, fn plugin_id ->
          Task.async(fn ->
            {name, marketplace} = parse_plugin_identifier(plugin_id)

            if is_nil(marketplace) or
                 not MapSet.member?(marketplace_names, String.downcase(marketplace)) do
              nil
            else
              all_installations =
                get_in(installed_plugins, ["plugins", plugin_id]) || []

              if all_installations == [] do
                nil
              else
                relevant =
                  Enum.filter(all_installations, &installation_relevant_to_current_project?/1)

                if relevant == [] do
                  nil
                else
                  update_plugin(plugin_id, relevant)
                end
              end
            end
          end)
        end)

      tasks
      |> Task.await_many(60_000)
      |> Enum.filter(&(not is_nil(&1)))
    end
  end

  @doc """
  Auto-update marketplaces and plugins in the background (fire-and-forget).

  Checks which marketplaces have autoUpdate enabled, refreshes them, then
  updates installed plugins from those marketplaces. Notifies via callback
  if any plugins were updated.

  Called from startup; errors are logged and suppressed.
  """
  @spec auto_update_marketplaces_and_plugins_in_background() :: :ok
  def auto_update_marketplaces_and_plugins_in_background do
    Task.start(fn ->
      if should_skip_plugin_autoupdate?() do
        Logger.debug("Plugin autoupdate: skipped (auto-updater disabled)")
      else
        try do
          auto_update_enabled_marketplaces = get_auto_update_enabled_marketplaces()

          if MapSet.size(auto_update_enabled_marketplaces) == 0 do
            :ok
          else
            # Refresh marketplaces with autoUpdate enabled
            auto_update_enabled_marketplaces
            |> MapSet.to_list()
            |> Task.async_stream(
              fn name ->
                try do
                  refresh_marketplace(name, disable_credential_helper: true)
                rescue
                  e ->
                    Logger.warning(
                      "Plugin autoupdate: failed to refresh marketplace #{name}: #{Exception.message(e)}"
                    )
                end
              end,
              max_concurrency: 4,
              timeout: 120_000,
              on_timeout: :kill_task
            )
            |> Enum.to_list()

            Logger.debug("Plugin autoupdate: checking installed plugins")
            updated_plugins = update_plugins_for_marketplaces(auto_update_enabled_marketplaces)

            if updated_plugins != [] do
              callback = :persistent_term.get(@callback_key, nil)

              if callback do
                callback.(updated_plugins)
              else
                :persistent_term.put(@pending_notification_key, updated_plugins)
              end
            end
          end
        rescue
          e -> Logger.error("Plugin autoupdate error: #{Exception.message(e)}")
        end
      end
    end)

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp get_auto_update_enabled_marketplaces do
    config = load_known_marketplaces_config()
    declared = get_declared_marketplaces()

    config
    |> Enum.reduce(MapSet.new(), fn {name, entry}, acc ->
      declared_auto_update =
        get_in(declared, [name, "autoUpdate"]) ||
          get_in(declared, [name, :auto_update])

      auto_update =
        if not is_nil(declared_auto_update) do
          declared_auto_update
        else
          is_marketplace_auto_update?(name, entry)
        end

      if auto_update do
        MapSet.put(acc, String.downcase(name))
      else
        acc
      end
    end)
  end

  defp update_plugin(plugin_id, installations) do
    was_updated =
      Enum.any?(installations, fn %{"scope" => scope} ->
        case update_plugin_op(plugin_id, scope) do
          {:ok, %{success: true, already_up_to_date: false} = result} ->
            Logger.debug(
              "Plugin autoupdate: updated #{plugin_id} from #{result[:old_version]} to #{result[:new_version]}"
            )
            true

          {:ok, %{already_up_to_date: true}} ->
            false

          {:ok, result} ->
            Logger.warning(
              "Plugin autoupdate: failed to update #{plugin_id}: #{result[:message]}"
            )
            false

          {:error, reason} ->
            Logger.warning(
              "Plugin autoupdate: error updating #{plugin_id}: #{inspect(reason)}"
            )
            false
        end
      end)

    if was_updated, do: plugin_id, else: nil
  end

  defp parse_plugin_name(plugin_id) do
    case String.split(plugin_id, "@", parts: 2) do
      [name, _] -> name
      [name] -> name
    end
  end

  defp parse_plugin_identifier(plugin_id) do
    case String.split(plugin_id, "@", parts: 2) do
      [name, marketplace] -> {name, marketplace}
      [name] -> {name, nil}
    end
  end

  # Bridge helpers

  defp has_pending_updates? do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.InstalledPluginsManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.InstalledPluginsManager,
           :has_pending_updates?,
           0
         ) do
      ClaudeCode.Utils.Plugins.InstalledPluginsManager.has_pending_updates?()
    else
      false
    end
  end

  defp get_pending_updates_details do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.InstalledPluginsManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.InstalledPluginsManager,
           :get_pending_updates_details,
           0
         ) do
      ClaudeCode.Utils.Plugins.InstalledPluginsManager.get_pending_updates_details()
    else
      []
    end
  end

  defp load_installed_plugins_from_disk do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.InstalledPluginsManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.InstalledPluginsManager,
           :load_installed_plugins_from_disk,
           0
         ) do
      ClaudeCode.Utils.Plugins.InstalledPluginsManager.load_installed_plugins_from_disk()
    else
      %{"plugins" => %{}}
    end
  end

  defp installation_relevant_to_current_project?(installation) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.InstalledPluginsManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.InstalledPluginsManager,
           :installation_relevant_to_current_project?,
           1
         ) do
      ClaudeCode.Utils.Plugins.InstalledPluginsManager.installation_relevant_to_current_project?(
        installation
      )
    else
      true
    end
  end

  defp load_known_marketplaces_config do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.MarketplaceManager,
           :load_known_marketplaces_config_sync,
           0
         ) do
      ClaudeCode.Utils.Plugins.MarketplaceManager.load_known_marketplaces_config_sync()
    else
      %{}
    end
  end

  defp get_declared_marketplaces do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.MarketplaceManager,
           :get_declared_marketplaces,
           0
         ) do
      ClaudeCode.Utils.Plugins.MarketplaceManager.get_declared_marketplaces()
    else
      %{}
    end
  end

  defp is_marketplace_auto_update?(name, entry) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.Schemas) and
         function_exported?(ClaudeCode.Utils.Plugins.Schemas, :marketplace_auto_update?, 2) do
      ClaudeCode.Utils.Plugins.Schemas.marketplace_auto_update?(name, entry)
    else
      false
    end
  end

  defp refresh_marketplace(name, opts) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.MarketplaceManager,
           :refresh_marketplace,
           2
         ) do
      ClaudeCode.Utils.Plugins.MarketplaceManager.refresh_marketplace(name, opts)
    else
      :ok
    end
  end

  defp update_plugin_op(plugin_id, scope) do
    if Code.ensure_loaded?(ClaudeCode.Services.Plugins.PluginOperations) and
         function_exported?(
           ClaudeCode.Services.Plugins.PluginOperations,
           :update_plugin_op,
           2
         ) do
      ClaudeCode.Services.Plugins.PluginOperations.update_plugin_op(plugin_id, scope)
    else
      {:error, :not_available}
    end
  end

  defp should_skip_plugin_autoupdate? do
    if Code.ensure_loaded?(ClaudeCode.Utils.Config) and
         function_exported?(ClaudeCode.Utils.Config, :should_skip_plugin_autoupdate?, 0) do
      ClaudeCode.Utils.Config.should_skip_plugin_autoupdate?()
    else
      false
    end
  end
end
