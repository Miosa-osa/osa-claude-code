defmodule ClaudeCode.Utils.Plugins.LoadPluginHooks do
  @moduledoc """
  Load and register hooks from enabled plugins.

  Mirrors `plugins/loadPluginHooks.ts`.

  Collects all hook matchers from enabled plugins and registers them with
  the bootstrap state's hook registry. The clear-then-register is done as an
  atomic pair inside `load_plugin_hooks/0` so old hooks stay valid until the
  fresh load swaps them out.

  Hot reload is supported via `setup_plugin_hook_hot_reload/0`, which
  subscribes to settings changes and reloads when plugin-affecting settings
  (enabledPlugins, extraKnownMarketplaces, policy lists) change.

  ## Hook events

  All standard hook events are supported:
  PreToolUse, PostToolUse, PostToolUseFailure, PermissionDenied,
  Notification, UserPromptSubmit, SessionStart, SessionEnd, Stop,
  StopFailure, SubagentStart, SubagentStop, PreCompact, PostCompact,
  PermissionRequest, Setup, TeammateIdle, TaskCreated, TaskCompleted,
  Elicitation, ElicitationResult, ConfigChange, WorktreeCreate,
  WorktreeRemove, InstructionsLoaded, CwdChanged, FileChanged.
  """

  require Logger

  @hook_events ~w(
    PreToolUse PostToolUse PostToolUseFailure PermissionDenied
    Notification UserPromptSubmit SessionStart SessionEnd Stop
    StopFailure SubagentStart SubagentStop PreCompact PostCompact
    PermissionRequest Setup TeammateIdle TaskCreated TaskCompleted
    Elicitation ElicitationResult ConfigChange WorktreeCreate
    WorktreeRemove InstructionsLoaded CwdChanged FileChanged
  )

  @cache_key :cc_plugin_hooks_cache
  @hot_reload_key :cc_plugin_hooks_hot_reload_subscribed
  @snapshot_key :cc_plugin_hooks_settings_snapshot

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Load and register hooks from all enabled plugins. Memoized per process.

  The clear-then-register is atomic: old hooks stay registered until this
  function completes, then they are atomically replaced.
  """
  @spec load_plugin_hooks() :: :ok
  def load_plugin_hooks do
    case :persistent_term.get(@cache_key, :miss) do
      :miss ->
        do_load_plugin_hooks()
        :persistent_term.put(@cache_key, true)
        :ok

      true ->
        :ok
    end
  end

  @doc "Clear the in-process hook cache (does NOT wipe registered hooks)."
  @spec clear_plugin_hook_cache() :: :ok
  def clear_plugin_hook_cache do
    :persistent_term.erase(@cache_key)
    :ok
  end

  @doc """
  Remove hooks from plugins no longer in the enabled set, without adding
  hooks from newly-enabled plugins.

  Called from `clear_all_caches/0` so uninstalled/disabled plugins stop
  firing hooks immediately, while newly-enabled plugins wait for a full
  reload.
  """
  @spec prune_removed_plugin_hooks() :: :ok
  def prune_removed_plugin_hooks do
    unless bootstrap_has_registered_hooks?() do
      :ok
    else
      {enabled, _errors} = load_all_plugins_cache_only()
      enabled_roots = MapSet.new(enabled, & &1.path)
      do_prune_hooks(enabled_roots)
    end
  end

  @doc """
  Set up hot reload for plugin hooks when settings change.
  Idempotent — subsequent calls are no-ops.
  """
  @spec setup_plugin_hook_hot_reload() :: :ok
  def setup_plugin_hook_hot_reload do
    if :persistent_term.get(@hot_reload_key, false) do
      :ok
    else
      :persistent_term.put(@hot_reload_key, true)
      snapshot = get_plugin_affecting_settings_snapshot()
      :persistent_term.put(@snapshot_key, snapshot)
      subscribe_to_settings_changes()
      :ok
    end
  end

  @doc """
  Build a stable snapshot string of the settings that feed into plugin loading.

  Exported for testing.
  """
  @spec get_plugin_affecting_settings_snapshot() :: String.t()
  def get_plugin_affecting_settings_snapshot do
    merged = get_merged_settings()
    policy = get_policy_settings()

    enabled_plugins =
      (Map.get(merged, "enabledPlugins") || Map.get(merged, :enabled_plugins) || %{})
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Map.new()

    extra_known =
      (Map.get(merged, "extraKnownMarketplaces") || Map.get(merged, :extra_known_marketplaces) || %{})
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Map.new()

    strict = Map.get(policy, "strictKnownMarketplaces") || Map.get(policy, :strict_known_marketplaces) || []
    blocked = Map.get(policy, "blockedMarketplaces") || Map.get(policy, :blocked_marketplaces) || []

    Jason.encode!(%{
      enabledPlugins: enabled_plugins,
      extraKnownMarketplaces: extra_known,
      strictKnownMarketplaces: strict,
      blockedMarketplaces: blocked
    })
  end

  @doc "Reset hot reload subscription state. Only for testing."
  @spec reset_hot_reload_state() :: :ok
  def reset_hot_reload_state do
    :persistent_term.erase(@hot_reload_key)
    :persistent_term.erase(@snapshot_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private loading
  # ---------------------------------------------------------------------------

  defp do_load_plugin_hooks do
    {enabled, _errors} = load_all_plugins_cache_only()

    all_hooks =
      Enum.reduce(enabled, empty_hooks(), fn plugin, acc ->
        if plugin[:hooks_config] do
          Logger.debug("Loading hooks from plugin: #{plugin.name}")
          merge_plugin_hooks(acc, plugin)
        else
          acc
        end
      end)

    # Atomic clear-then-register
    bootstrap_clear_plugin_hooks()
    bootstrap_register_hook_callbacks(all_hooks)

    total =
      Enum.reduce(all_hooks, 0, fn {_event, matchers}, sum ->
        sum + Enum.reduce(matchers, 0, fn m, s -> s + length(Map.get(m, :hooks, [])) end)
      end)

    Logger.debug("Registered #{total} hooks from #{length(enabled)} plugins")
    :ok
  end

  defp merge_plugin_hooks(acc, plugin) do
    Enum.reduce(plugin.hooks_config, acc, fn {event, matchers}, ev_acc ->
      if event in @hook_events do
        plugin_matchers =
          matchers
          |> Enum.filter(fn m -> length(Map.get(m, :hooks, [])) > 0 end)
          |> Enum.map(fn m ->
            Map.merge(m, %{
              plugin_root: plugin.path,
              plugin_name: plugin.name,
              plugin_id: plugin.source
            })
          end)

        Map.update(ev_acc, event, plugin_matchers, &(&1 ++ plugin_matchers))
      else
        ev_acc
      end
    end)
  end

  defp do_prune_hooks(enabled_roots) do
    current = bootstrap_get_registered_hooks()

    if current do
      survivors =
        Enum.reduce(current, %{}, fn {event, matchers}, acc ->
          kept = Enum.filter(matchers, fn m ->
            Map.has_key?(m, :plugin_root) and MapSet.member?(enabled_roots, m.plugin_root)
          end)

          if kept != [], do: Map.put(acc, event, kept), else: acc
        end)

      bootstrap_clear_plugin_hooks()
      bootstrap_register_hook_callbacks(survivors)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Hot reload subscription
  # ---------------------------------------------------------------------------

  defp subscribe_to_settings_changes do
    if Code.ensure_loaded?(ClaudeCode.Utils.Settings.ChangeDetector) do
      ClaudeCode.Utils.Settings.ChangeDetector.subscribe(fn source ->
        if source == :policy_settings do
          new_snapshot = get_plugin_affecting_settings_snapshot()
          old_snapshot = :persistent_term.get(@snapshot_key, nil)

          if new_snapshot == old_snapshot do
            Logger.debug("Plugin hooks: skipping reload, plugin-affecting settings unchanged")
          else
            :persistent_term.put(@snapshot_key, new_snapshot)
            Logger.debug("Plugin hooks: reloading due to plugin-affecting settings change")

            # Clear caches and reload
            if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.PluginLoader) do
              ClaudeCode.Utils.Plugins.PluginLoader.clear_plugin_cache("loadPluginHooks: plugin-affecting settings changed")
            end

            clear_plugin_hook_cache()
            Task.start(fn -> load_plugin_hooks() end)
          end
        end
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Bootstrap bridge helpers
  # ---------------------------------------------------------------------------

  defp empty_hooks do
    Map.new(@hook_events, fn e -> {e, []} end)
  end

  defp bootstrap_has_registered_hooks? do
    Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
      function_exported?(ClaudeCode.Bootstrap.State, :get_registered_hooks, 0) and
      not is_nil(ClaudeCode.Bootstrap.State.get_registered_hooks())
  end

  defp bootstrap_get_registered_hooks do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
         function_exported?(ClaudeCode.Bootstrap.State, :get_registered_hooks, 0) do
      ClaudeCode.Bootstrap.State.get_registered_hooks()
    else
      nil
    end
  end

  defp bootstrap_clear_plugin_hooks do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
         function_exported?(ClaudeCode.Bootstrap.State, :clear_registered_plugin_hooks, 0) do
      ClaudeCode.Bootstrap.State.clear_registered_plugin_hooks()
    end
  end

  defp bootstrap_register_hook_callbacks(hooks) do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
         function_exported?(ClaudeCode.Bootstrap.State, :register_hook_callbacks, 1) do
      ClaudeCode.Bootstrap.State.register_hook_callbacks(hooks)
    end
  end

  defp load_all_plugins_cache_only do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.PluginLoader) and
         function_exported?(ClaudeCode.Utils.Plugins.PluginLoader, :load_all_plugins_cache_only, 0) do
      ClaudeCode.Utils.Plugins.PluginLoader.load_all_plugins_cache_only()
    else
      {[], []}
    end
  end

  defp get_merged_settings do
    if Code.ensure_loaded?(ClaudeCode.Utils.Settings.Settings) and
         function_exported?(ClaudeCode.Utils.Settings.Settings, :get_settings_deprecated, 0) do
      ClaudeCode.Utils.Settings.Settings.get_settings_deprecated() || %{}
    else
      %{}
    end
  end

  defp get_policy_settings do
    if Code.ensure_loaded?(ClaudeCode.Utils.Settings.Settings) and
         function_exported?(ClaudeCode.Utils.Settings.Settings, :get_settings_for_source, 1) do
      ClaudeCode.Utils.Settings.Settings.get_settings_for_source(:policy_settings) || %{}
    else
      %{}
    end
  end
end
