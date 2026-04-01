defmodule ClaudeCode.Utils.Plugins.InstalledPluginsManager do
  @moduledoc """
  Manages plugin installation metadata stored in `installed_plugins.json`.

  Mirrors `plugins/installedPluginsManager.ts`.

  Separates plugin installation state (global, on-disk) from enabled/disabled
  state (per-repository in `.claude/settings.json`). The `installed_plugins.json`
  file tracks:
  - Which plugins are installed globally
  - Installation metadata (version, timestamps, paths, git commit SHA)

  ## File format

  The file uses a V2 schema:

  ```json
  {
    "version": 2,
    "plugins": {
      "my-plugin@my-marketplace": [
        {
          "scope": "user",
          "installPath": "~/.claude/plugins/cache/my-marketplace/my-plugin/1.0.0",
          "version": "1.0.0",
          "installedAt": "2024-01-01T00:00:00.000Z",
          "lastUpdated": "2024-01-01T00:00:00.000Z"
        }
      ]
    }
  }
  ```

  ## In-memory vs disk state

  - `get_in_memory_installed_plugins/0` — session snapshot (stable, not updated by background ops)
  - `load_installed_plugins_from_disk/0` — always reads from disk (bypasses cache)
  """

  use GenServer

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginDirectories
  alias ClaudeCode.Utils.Plugins.PluginLoader

  # ETS table name for the in-memory session snapshot
  @session_table :cc_installed_plugins_session
  # ETS table name for the disk read cache
  @disk_cache_table :cc_installed_plugins_disk_cache

  # ---------------------------------------------------------------------------
  # File paths
  # ---------------------------------------------------------------------------

  @doc "Return the path to `installed_plugins.json`."
  @spec get_installed_plugins_file_path() :: String.t()
  def get_installed_plugins_file_path do
    Path.join(PluginDirectories.get_plugins_directory(), "installed_plugins.json")
  end

  @doc "Return the path to the legacy `installed_plugins_v2.json` file (migration only)."
  @spec get_installed_plugins_v2_file_path() :: String.t()
  def get_installed_plugins_v2_file_path do
    Path.join(PluginDirectories.get_plugins_directory(), "installed_plugins_v2.json")
  end

  # ---------------------------------------------------------------------------
  # GenServer lifecycle
  # ---------------------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@session_table, [:named_table, :public, :set])
    :ets.new(@disk_cache_table, [:named_table, :public, :set])
    {:ok, %{}}
  end

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Clear the installed plugins disk cache. Forces a fresh read next time.

  Also clears the in-memory session state — only call at startup or in tests.
  """
  @spec clear_installed_plugins_cache() :: :ok
  def clear_installed_plugins_cache do
    :ets.delete_all_objects(@disk_cache_table)
    :ets.delete_all_objects(@session_table)
    Logger.debug("Cleared installed plugins cache")
    :ok
  end

  @doc """
  Load the installed plugins file from disk, returning a V2 format map.

  Returns cached result when available. Returns empty V2 map on error.
  """
  @spec load_installed_plugins_v2() :: map()
  def load_installed_plugins_v2 do
    case :ets.lookup(@disk_cache_table, :data) do
      [{:data, data}] ->
        data

      [] ->
        data = read_and_parse_installed_plugins()
        :ets.insert(@disk_cache_table, {:data, data})
        data
    end
  end

  @doc """
  Get the session-level in-memory snapshot of installed plugins.

  Loaded at startup; NOT updated by background operations.
  """
  @spec get_in_memory_installed_plugins() :: map()
  def get_in_memory_installed_plugins do
    case :ets.lookup(@session_table, :data) do
      [{:data, data}] ->
        data

      [] ->
        data = load_installed_plugins_v2()
        :ets.insert(@session_table, {:data, data})
        data
    end
  end

  @doc """
  Load installed plugins directly from disk, bypassing all caches.

  Used by background operations that need the current disk state without
  affecting the running session's view.
  """
  @spec load_installed_plugins_from_disk() :: map()
  def load_installed_plugins_from_disk do
    read_and_parse_installed_plugins()
  end

  @doc """
  Add or update a plugin installation entry at a specific scope.

  Updates both the disk file and the disk cache. Does NOT update the
  in-memory session snapshot (background-update semantics).
  """
  @spec add_installed_plugin(String.t(), map(), atom(), String.t() | nil) :: :ok
  def add_installed_plugin(plugin_id, metadata, scope \\ :user, project_path \\ nil) do
    data = load_installed_plugins_from_disk()
    installations = Map.get(data.plugins || %{}, plugin_id, [])

    scope_str = to_string(scope)
    project_path_str = if project_path, do: to_string(project_path), else: nil

    existing_index =
      Enum.find_index(installations, fn entry ->
        entry["scope"] == scope_str and entry["projectPath"] == project_path_str
      end)

    now = DateTime.utc_now() |> DateTime.to_iso8601()

    new_entry =
      %{
        "scope" => scope_str,
        "installPath" => metadata.install_path || Map.get(metadata, "installPath"),
        "version" => metadata.version || Map.get(metadata, "version"),
        "installedAt" => metadata.installed_at || Map.get(metadata, "installedAt") || now,
        "lastUpdated" => now,
        "gitCommitSha" => metadata.git_commit_sha || Map.get(metadata, "gitCommitSha")
      }
      |> then(fn e -> if project_path_str, do: Map.put(e, "projectPath", project_path_str), else: e end)
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Map.new()

    updated_installations =
      if existing_index do
        List.replace_at(installations, existing_index, new_entry)
      else
        installations ++ [new_entry]
      end

    updated_plugins = Map.put(data.plugins || %{}, plugin_id, updated_installations)
    updated_data = %{data | plugins: updated_plugins}

    save_installed_plugins_v2(updated_data)

    Logger.debug("Added/updated installation for #{plugin_id} at scope #{scope_str}")
    :ok
  end

  @doc """
  Remove a plugin installation entry from a specific scope.
  """
  @spec remove_plugin_installation(String.t(), atom(), String.t() | nil) :: :ok
  def remove_plugin_installation(plugin_id, scope, project_path \\ nil) do
    data = load_installed_plugins_from_disk()
    scope_str = to_string(scope)
    project_path_str = if project_path, do: to_string(project_path), else: nil

    case Map.get(data.plugins || %{}, plugin_id) do
      nil ->
        :ok

      installations ->
        remaining =
          Enum.reject(installations, fn entry ->
            entry["scope"] == scope_str and entry["projectPath"] == project_path_str
          end)

        updated_plugins =
          if remaining == [] do
            Map.delete(data.plugins, plugin_id)
          else
            Map.put(data.plugins, plugin_id, remaining)
          end

        updated_data = %{data | plugins: updated_plugins}
        save_installed_plugins_v2(updated_data)

        Logger.debug("Removed installation for #{plugin_id} at scope #{scope_str}")
        :ok
    end
  end

  @doc """
  Remove all plugin entries belonging to a specific marketplace.

  Returns `{:ok, %{orphaned_paths: [...], removed_plugin_ids: [...]}}`.
  """
  @spec remove_all_plugins_for_marketplace(String.t()) ::
          {:ok, %{orphaned_paths: [String.t()], removed_plugin_ids: [String.t()]}}
  def remove_all_plugins_for_marketplace(marketplace_name)
      when is_binary(marketplace_name) and marketplace_name != "" do
    data = load_installed_plugins_from_disk()
    suffix = "@#{marketplace_name}"

    {orphaned_paths, removed_ids, remaining_plugins} =
      Enum.reduce(data.plugins || %{}, {[], [], %{}}, fn {plugin_id, installations}, {paths, ids, plugins} ->
        if String.ends_with?(plugin_id, suffix) do
          new_paths =
            Enum.reduce(installations, paths, fn entry, acc ->
              case Map.get(entry, "installPath") do
                nil -> acc
                path -> [path | acc]
              end
            end)

          Logger.debug("Removed installed plugin for marketplace removal: #{plugin_id}")
          {new_paths, [plugin_id | ids], plugins}
        else
          {paths, ids, Map.put(plugins, plugin_id, installations)}
        end
      end)

    if removed_ids != [] do
      updated_data = %{data | plugins: remaining_plugins}
      save_installed_plugins_v2(updated_data)
    end

    {:ok, %{orphaned_paths: Enum.reverse(orphaned_paths), removed_plugin_ids: Enum.reverse(removed_ids)}}
  end

  def remove_all_plugins_for_marketplace(_), do: {:ok, %{orphaned_paths: [], removed_plugin_ids: []}}

  @doc """
  Update a plugin's install path on disk only, without modifying in-memory state.

  Used by background updater to record new version on disk while the session
  continues using the old version.
  """
  @spec update_installation_path_on_disk(
          String.t(),
          atom(),
          String.t() | nil,
          String.t(),
          String.t(),
          String.t() | nil
        ) :: :ok
  def update_installation_path_on_disk(plugin_id, scope, project_path, new_path, new_version, git_commit_sha \\ nil) do
    disk_data = load_installed_plugins_from_disk()
    scope_str = to_string(scope)
    project_path_str = if project_path, do: to_string(project_path), else: nil

    case Map.get(disk_data.plugins || %{}, plugin_id) do
      nil ->
        Logger.debug("Cannot update #{plugin_id} on disk: plugin not found in installed plugins")
        :ok

      installations ->
        entry_index =
          Enum.find_index(installations, fn e ->
            e["scope"] == scope_str and e["projectPath"] == project_path_str
          end)

        case entry_index do
          nil ->
            Logger.debug("Cannot update #{plugin_id} on disk: no installation for scope #{scope_str}")
            :ok

          idx ->
            existing = Enum.at(installations, idx)
            now = DateTime.utc_now() |> DateTime.to_iso8601()

            updated =
              existing
              |> Map.put("installPath", new_path)
              |> Map.put("version", new_version)
              |> Map.put("lastUpdated", now)
              |> then(fn e ->
                if git_commit_sha, do: Map.put(e, "gitCommitSha", git_commit_sha), else: e
              end)

            updated_installations = List.replace_at(installations, idx, updated)
            updated_plugins = Map.put(disk_data.plugins, plugin_id, updated_installations)
            updated_data = %{disk_data | plugins: updated_plugins}

            # Write to disk only — clear disk cache, do NOT update in-memory state
            write_plugins_file(get_installed_plugins_file_path(), updated_data)
            :ets.delete_all_objects(@disk_cache_table)

            Logger.debug("Updated #{plugin_id} on disk to version #{new_version} at #{new_path}")
            :ok
        end
    end
  end

  @doc """
  Return `true` if there are pending updates (disk differs from in-memory session state).
  """
  @spec has_pending_updates?() :: boolean()
  def has_pending_updates? do
    memory_state = get_in_memory_installed_plugins()
    disk_state = load_installed_plugins_from_disk()

    Enum.any?(disk_state.plugins || %{}, fn {plugin_id, disk_installations} ->
      memory_installations = Map.get(memory_state.plugins || %{}, plugin_id, [])

      Enum.any?(disk_installations, fn disk_entry ->
        memory_entry =
          Enum.find(memory_installations, fn m ->
            m["scope"] == disk_entry["scope"] and m["projectPath"] == disk_entry["projectPath"]
          end)

        memory_entry && memory_entry["installPath"] != disk_entry["installPath"]
      end)
    end)
  end

  @doc "Return the count of installations where disk differs from in-memory."
  @spec get_pending_update_count() :: non_neg_integer()
  def get_pending_update_count do
    memory_state = get_in_memory_installed_plugins()
    disk_state = load_installed_plugins_from_disk()

    Enum.reduce(disk_state.plugins || %{}, 0, fn {plugin_id, disk_installations}, count ->
      memory_installations = Map.get(memory_state.plugins || %{}, plugin_id, [])

      additions =
        Enum.count(disk_installations, fn disk_entry ->
          memory_entry =
            Enum.find(memory_installations, fn m ->
              m["scope"] == disk_entry["scope"] and m["projectPath"] == disk_entry["projectPath"]
            end)

          memory_entry && memory_entry["installPath"] != disk_entry["installPath"]
        end)

      count + additions
    end)
  end

  @doc "Return details about pending updates for display."
  @spec get_pending_updates_details() :: [map()]
  def get_pending_updates_details do
    memory_state = get_in_memory_installed_plugins()
    disk_state = load_installed_plugins_from_disk()

    Enum.flat_map(disk_state.plugins || %{}, fn {plugin_id, disk_installations} ->
      memory_installations = Map.get(memory_state.plugins || %{}, plugin_id, [])

      Enum.flat_map(disk_installations, fn disk_entry ->
        memory_entry =
          Enum.find(memory_installations, fn m ->
            m["scope"] == disk_entry["scope"] and m["projectPath"] == disk_entry["projectPath"]
          end)

        if memory_entry && memory_entry["installPath"] != disk_entry["installPath"] do
          [%{
            plugin_id: plugin_id,
            scope: disk_entry["scope"],
            old_version: memory_entry["version"] || "unknown",
            new_version: disk_entry["version"] || "unknown"
          }]
        else
          []
        end
      end)
    end)
  end

  @doc "Check if a plugin is installed relevant to the current project context."
  @spec plugin_installed?(String.t()) :: boolean()
  def plugin_installed?(plugin_id) when is_binary(plugin_id) do
    v2_data = load_installed_plugins_v2()
    installations = Map.get(v2_data.plugins || %{}, plugin_id, [])

    if installations == [] do
      false
    else
      Enum.any?(installations, &installation_relevant_to_current_project?/1)
    end
  end

  @doc """
  True if `inst` is relevant to the current project context.

  - `:user` / `:managed` scopes: always relevant (global)
  - `:project` / `:local` scopes: only if `projectPath` matches the current cwd
  """
  @spec installation_relevant_to_current_project?(map()) :: boolean()
  def installation_relevant_to_current_project?(%{"scope" => scope} = inst) do
    scope in ["user", "managed"] or inst["projectPath"] == get_original_cwd()
  end

  def installation_relevant_to_current_project?(_), do: true

  @doc "Get the git commit SHA for a directory (delegates to PluginVersioning)."
  @spec get_git_commit_sha(String.t()) :: String.t() | nil
  def get_git_commit_sha(dir_path) do
    ClaudeCode.Utils.Plugins.PluginVersioning.get_git_commit_sha(dir_path)
  end

  @doc "Reset the in-memory session state (for testing)."
  @spec reset_in_memory_state() :: :ok
  def reset_in_memory_state do
    :ets.delete_all_objects(@session_table)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Migration
  # ---------------------------------------------------------------------------

  @doc """
  Migrate to the single plugin file format.

  Consolidates the V1/V2 dual-file system into a single `installed_plugins.json`
  with `version: 2`. Runs once per session at startup.
  """
  @spec migrate_to_single_plugin_file() :: :ok
  def migrate_to_single_plugin_file do
    if migration_completed?() do
      :ok
    else
      do_migration()
      mark_migration_completed()
      :ok
    end
  end

  defp do_migration do
    main_path = get_installed_plugins_file_path()
    v2_path = get_installed_plugins_v2_file_path()

    # Case 1: Try renaming v2 → main
    case File.rename(v2_path, main_path) do
      :ok ->
        Logger.debug("Renamed installed_plugins_v2.json to installed_plugins.json")
        v2_data = load_installed_plugins_v2()
        cleanup_legacy_cache(v2_data)

      {:error, :enoent} ->
        # Case 2: v2 absent — check if main has V1 format
        case File.read(main_path) do
          {:error, :enoent} ->
            # Case 3: Neither file exists — nothing to migrate
            :ok

          {:ok, content} ->
            case Jason.decode(content) do
              {:ok, data} ->
                version = if is_integer(data["version"]), do: data["version"], else: 1

                if version == 1 do
                  v2_data = migrate_v1_to_v2(data)
                  write_plugins_file(main_path, v2_data)
                  Logger.debug("Converted installed_plugins.json from V1 to V2 format")
                  cleanup_legacy_cache(v2_data)
                end

              _ -> :ok
            end

          _ -> :ok
        end

      {:error, reason} ->
        Logger.error("Failed to rename installed_plugins_v2.json: #{inspect(reason)}")
    end
  end

  defp migrate_v1_to_v2(%{"plugins" => v1_plugins}) when is_map(v1_plugins) do
    v2_plugins =
      Map.new(v1_plugins, fn {plugin_id, plugin} ->
        versioned_path = PluginLoader.get_versioned_cache_path(plugin_id, plugin["version"] || "unknown")

        entry = %{
          "scope" => "user",
          "installPath" => versioned_path,
          "version" => plugin["version"],
          "installedAt" => plugin["installedAt"],
          "lastUpdated" => plugin["lastUpdated"],
          "gitCommitSha" => plugin["gitCommitSha"]
        }
        |> Enum.reject(fn {_, v} -> is_nil(v) end)
        |> Map.new()

        {plugin_id, [entry]}
      end)

    %{"version" => 2, "plugins" => v2_plugins}
  end

  defp migrate_v1_to_v2(_), do: %{"version" => 2, "plugins" => %{}}

  defp cleanup_legacy_cache(v2_data) do
    cache_path = PluginLoader.get_plugin_cache_path()

    referenced_paths =
      MapSet.new(
        Enum.flat_map(Map.get(v2_data, :plugins, %{}) |> Map.values() || [], fn installations ->
          Enum.map(installations, fn entry ->
            entry["installPath"] || Map.get(entry, :install_path)
          end)
          |> Enum.reject(&is_nil/1)
        end)
      )

    case File.ls(cache_path) do
      {:error, _} -> :ok
      {:ok, entries} ->
        Enum.each(entries, fn name ->
          entry_path = Path.join(cache_path, name)

          if File.dir?(entry_path) do
            has_versioned =
              case File.ls(entry_path) do
                {:ok, sub_entries} ->
                  Enum.any?(sub_entries, fn sub ->
                    sub_path = Path.join(entry_path, sub)
                    File.dir?(sub_path) and
                      case File.ls(sub_path) do
                        {:ok, versions} -> Enum.any?(versions, &File.dir?(Path.join(sub_path, &1)))
                        _ -> false
                      end
                  end)
                _ -> false
              end

            unless has_versioned or MapSet.member?(referenced_paths, entry_path) do
              case File.rm_rf(entry_path) do
                {:ok, _} -> Logger.debug("Cleaned up legacy cache directory: #{name}")
                _ -> :ok
              end
            end
          end
        end)
    end
  end

  defp migration_completed? do
    :persistent_term.get({__MODULE__, :migration_done}, false)
  end

  defp mark_migration_completed do
    :persistent_term.put({__MODULE__, :migration_done}, true)
  end

  @doc "Reset migration state (for testing)."
  @spec reset_migration_state() :: :ok
  def reset_migration_state do
    :persistent_term.erase({__MODULE__, :migration_done})
    :ok
  rescue
    _ -> :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp read_and_parse_installed_plugins do
    file_path = get_installed_plugins_file_path()

    case File.read(file_path) do
      {:error, :enoent} ->
        Logger.debug("installed_plugins.json doesn't exist, returning empty V2 object")
        %{version: 2, plugins: %{}}

      {:error, reason} ->
        Logger.error("Failed to read installed_plugins.json: #{inspect(reason)}. Starting with empty state.")
        %{version: 2, plugins: %{}}

      {:ok, content} ->
        case Jason.decode(content) do
          {:error, reason} ->
            Logger.error("Failed to parse installed_plugins.json: #{inspect(reason)}. Starting with empty state.")
            %{version: 2, plugins: %{}}

          {:ok, data} ->
            version = if is_integer(data["version"]), do: data["version"], else: 1

            result =
              if version == 1 do
                Logger.debug("Loaded and converted #{map_size(data["plugins"] || %{})} plugins from V1 format")
                migrate_v1_to_v2(data)
              else
                Logger.debug("Loaded #{map_size(data["plugins"] || %{})} installed plugins from #{file_path}")
                data
              end

            # Normalize to atom keys at top level for easy pattern matching
            %{
              version: result["version"] || 2,
              plugins: result["plugins"] || %{}
            }
        end
    end
  end

  defp save_installed_plugins_v2(data) do
    dir = PluginDirectories.get_plugins_directory()
    File.mkdir_p!(dir)
    file_path = get_installed_plugins_file_path()
    write_plugins_file(file_path, data)

    # Update disk cache
    normalized = %{
      version: Map.get(data, :version) || Map.get(data, "version") || 2,
      plugins: Map.get(data, :plugins) || Map.get(data, "plugins") || %{}
    }
    :ets.insert(@disk_cache_table, {:data, normalized})

    Logger.debug("Saved installed plugins to #{file_path}")
  end

  defp write_plugins_file(path, data) do
    json_data = %{
      "version" => Map.get(data, :version) || Map.get(data, "version") || 2,
      "plugins" => Map.get(data, :plugins) || Map.get(data, "plugins") || %{}
    }

    case Jason.encode(json_data, pretty: true) do
      {:ok, json} ->
        case File.write(path, json) do
          :ok -> :ok
          {:error, reason} ->
            Logger.error("Failed to write installed_plugins.json: #{inspect(reason)}")
        end

      {:error, reason} ->
        Logger.error("Failed to encode installed_plugins.json: #{inspect(reason)}")
    end
  end

  defp get_original_cwd do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
         function_exported?(ClaudeCode.Bootstrap.State, :get_original_cwd, 0) do
      ClaudeCode.Bootstrap.State.get_original_cwd()
    else
      File.cwd!()
    end
  end
end
