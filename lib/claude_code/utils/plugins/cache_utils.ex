defmodule ClaudeCode.Utils.Plugins.CacheUtils do
  @moduledoc """
  Plugin cache management utilities.

  Mirrors `plugins/cacheUtils.ts`.

  Provides:
  - `clear_all_plugin_caches/0` — invalidates in-memory plugin caches
  - `clear_all_caches/0` — full cache clear (plugins + commands + agents + prompts)
  - `mark_plugin_version_orphaned/1` — marks a versioned dir as orphaned
  - `cleanup_orphaned_plugin_versions_in_background/0` — 7-day deferred GC

  The cleanup logic uses a `.orphaned_at` sentinel file inside each orphaned
  version directory. Versions not in `installed_plugins.json` that have been
  orphaned for more than 7 days are deleted.
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginLoader

  @orphaned_at_filename ".orphaned_at"
  @cleanup_age_ms 7 * 24 * 60 * 60 * 1000

  # ---------------------------------------------------------------------------
  # Cache clearing
  # ---------------------------------------------------------------------------

  @doc "Clear all in-memory plugin component caches."
  @spec clear_all_plugin_caches() :: :ok
  def clear_all_plugin_caches do
    clear_optional_cache(ClaudeCode.Utils.Plugins.LoadPluginCommands, :clear_plugin_command_cache)
    clear_optional_cache(ClaudeCode.Utils.Plugins.LoadPluginAgents, :clear_plugin_agent_cache)
    clear_optional_cache(ClaudeCode.Utils.Plugins.LoadPluginHooks, :clear_plugin_hook_cache)
    clear_optional_cache(ClaudeCode.Utils.Plugins.LoadPluginOutputStyles, :clear_plugin_output_style_cache)
    clear_optional_cache(ClaudeCode.Utils.Plugins.PluginOptionsStorage, :clear_plugin_options_cache)

    # Prune hooks from plugins no longer in the enabled set
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.LoadPluginHooks) do
      Task.start(fn ->
        ClaudeCode.Utils.Plugins.LoadPluginHooks.prune_removed_plugin_hooks()
      end)
    end

    :ok
  end

  @doc "Clear all plugin caches plus commands, agents, prompts, and skills."
  @spec clear_all_caches() :: :ok
  def clear_all_caches do
    clear_all_plugin_caches()
    clear_optional_cache(ClaudeCode.Commands, :clear_commands_cache)
    clear_optional_cache(ClaudeCode.Tools.AgentTool, :clear_agent_definitions_cache)
    clear_optional_cache(ClaudeCode.Tools.SkillTool, :clear_prompt_cache)
    :ok
  end

  defp clear_optional_cache(module, function) do
    if Code.ensure_loaded?(module) and function_exported?(module, function, 0) do
      apply(module, function, [])
    end
  end

  # ---------------------------------------------------------------------------
  # Orphaned version marking
  # ---------------------------------------------------------------------------

  @doc """
  Mark a plugin version directory as orphaned.

  Writes a `.orphaned_at` sentinel file containing the current Unix timestamp.
  Called when a plugin is uninstalled or updated to a new version.
  """
  @spec mark_plugin_version_orphaned(String.t()) :: :ok
  def mark_plugin_version_orphaned(version_path) when is_binary(version_path) do
    path = Path.join(version_path, @orphaned_at_filename)

    case File.write(path, "#{System.system_time(:millisecond)}") do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.debug("Failed to write .orphaned_at: #{version_path}: #{inspect(reason)}")
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Background cleanup
  # ---------------------------------------------------------------------------

  @doc """
  Clean up orphaned plugin versions that have been orphaned for more than 7 days.

  Runs asynchronously (fire-and-forget). Skipped in zip-cache mode.

  Pass 1: Remove `.orphaned_at` from installed versions (clears stale markers).
  Pass 2: For each cached version not in `installed_plugins.json`:
  - If no `.orphaned_at` exists: create it (handles old installs / manual edits)
  - If `.orphaned_at` is older than 7 days: delete the version directory
  """
  @spec cleanup_orphaned_plugin_versions_in_background() :: :ok
  def cleanup_orphaned_plugin_versions_in_background do
    Task.start(fn ->
      try do
        do_cleanup_orphaned_versions()
      rescue
        e -> Logger.debug("Plugin cache cleanup failed: #{Exception.message(e)}")
      end
    end)

    :ok
  end

  defp do_cleanup_orphaned_versions do
    installed_versions = get_installed_version_paths()

    if is_nil(installed_versions) do
      :ok
    else
      cache_path = PluginLoader.get_plugin_cache_path()
      now = System.system_time(:millisecond)

      # Pass 1: Remove .orphaned_at from installed versions
      Enum.each(installed_versions, &remove_orphaned_at_marker/1)

      # Pass 2: Process each cache entry
      case File.ls(cache_path) do
        {:ok, marketplace_names} ->
          Enum.each(marketplace_names, fn marketplace ->
            marketplace_path = Path.join(cache_path, marketplace)

            if File.dir?(marketplace_path) do
              case File.ls(marketplace_path) do
                {:ok, plugin_names} ->
                  Enum.each(plugin_names, fn plugin ->
                    plugin_path = Path.join(marketplace_path, plugin)

                    if File.dir?(plugin_path) do
                      case File.ls(plugin_path) do
                        {:ok, versions} ->
                          Enum.each(versions, fn version ->
                            version_path = Path.join(plugin_path, version)

                            if File.dir?(version_path) and not MapSet.member?(installed_versions, version_path) do
                              process_orphaned_plugin_version(version_path, now)
                            end
                          end)

                          remove_if_empty(plugin_path)

                        _ -> :ok
                      end
                    end
                  end)

                  remove_if_empty(marketplace_path)

                _ -> :ok
              end
            end
          end)

        _ -> :ok
      end
    end
  end

  defp get_installed_version_paths do
    try do
      if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.InstalledPluginsManager) do
        data = ClaudeCode.Utils.Plugins.InstalledPluginsManager.load_installed_plugins_from_disk()
        paths = MapSet.new()

        Enum.reduce(data.plugins || %{}, paths, fn {_id, installations}, acc ->
          Enum.reduce(installations, acc, fn entry, set ->
            if entry.install_path, do: MapSet.put(set, entry.install_path), else: set
          end)
        end)
      else
        nil
      end
    rescue
      e ->
        Logger.debug("Failed to load installed plugins: #{Exception.message(e)}")
        nil
    end
  end

  defp remove_orphaned_at_marker(version_path) do
    path = Path.join(version_path, @orphaned_at_filename)

    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} ->
        Logger.debug("Failed to remove .orphaned_at: #{version_path}: #{inspect(reason)}")
        :ok
    end
  end

  defp process_orphaned_plugin_version(version_path, now) do
    orphaned_at_path = Path.join(version_path, @orphaned_at_filename)

    case File.stat(orphaned_at_path) do
      {:error, :enoent} ->
        mark_plugin_version_orphaned(version_path)

      {:ok, %File.Stat{mtime: mtime}} ->
        # Convert erlang mtime tuple to milliseconds
        orphaned_at_ms = :calendar.datetime_to_gregorian_seconds(mtime) * 1000
        epoch_offset = :calendar.datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}) * 1000
        orphaned_at = orphaned_at_ms - epoch_offset

        if now - orphaned_at > @cleanup_age_ms do
          case File.rm_rf(version_path) do
            {:ok, _} -> :ok
            {:error, reason, path} ->
              Logger.debug("Failed to delete orphaned version: #{path}: #{inspect(reason)}")
          end
        end

      {:error, reason} ->
        Logger.debug("Failed to stat orphaned marker: #{version_path}: #{inspect(reason)}")
    end
  end

  defp remove_if_empty(dir_path) do
    case File.ls(dir_path) do
      {:ok, []} ->
        case File.rm_rf(dir_path) do
          {:ok, _} -> :ok
          {:error, reason, path} ->
            Logger.debug("Failed to remove empty dir: #{path}: #{inspect(reason)}")
        end

      _ -> :ok
    end
  end
end
