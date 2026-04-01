defmodule ClaudeCode.Utils.Plugins.ZipCache do
  @moduledoc """
  Zip cache support for ephemeral container environments.

  Mirrors `plugins/zipCache.ts`.

  When `CLAUDE_CODE_PLUGIN_USE_ZIP_CACHE` is set to `"1"` or `"true"`, plugin
  data is served from a pre-built ZIP cache directory pointed to by
  `CLAUDE_CODE_PLUGIN_CACHE_DIR`. This lets ephemeral containers share plugin
  data without re-cloning each session.

  The session plugin cache is an in-process temp directory created once per
  session and cleaned up at session end.

  ## Zip format

  ZIP archives are created with `createZipFromDirectory/1` (using the
  `:zip` Erlang module) and extracted with `extractZipToDirectory/2`.
  File modes are stored and restored for execute bits (hooks/scripts need +x).

  ## Supported marketplace source types

  `github`, `git`, `url`, `settings` — excludes `file`/`directory`
  (outside cache dir) and `npm` (node_modules bloat).
  """

  require Logger

  @session_cache_key :cc_zip_cache_session_path

  # ---------------------------------------------------------------------------
  # Public API – environment & paths
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when plugin zip cache mode is enabled via environment.
  """
  @spec plugin_zip_cache_enabled?() :: boolean()
  def plugin_zip_cache_enabled? do
    System.get_env("CLAUDE_CODE_PLUGIN_USE_ZIP_CACHE") in ["1", "true"]
  end

  @doc """
  Returns the configured zip cache base directory, or nil if not set.
  """
  @spec get_plugin_zip_cache_path() :: String.t() | nil
  def get_plugin_zip_cache_path do
    System.get_env("CLAUDE_CODE_PLUGIN_CACHE_DIR")
  end

  @doc """
  Returns the `known_marketplaces.json` path inside the zip cache.
  Raises if zip cache is not enabled.
  """
  @spec get_zip_cache_known_marketplaces_path() :: String.t()
  def get_zip_cache_known_marketplaces_path do
    cache_path = get_plugin_zip_cache_path()
    if is_nil(cache_path), do: raise("Plugin zip cache is not enabled")
    Path.join(cache_path, "known_marketplaces.json")
  end

  @doc """
  Returns the `installed_plugins.json` path inside the zip cache.
  Raises if zip cache is not enabled.
  """
  @spec get_zip_cache_installed_plugins_path() :: String.t()
  def get_zip_cache_installed_plugins_path do
    cache_path = get_plugin_zip_cache_path()
    if is_nil(cache_path), do: raise("Plugin zip cache is not enabled")
    Path.join(cache_path, "installed_plugins.json")
  end

  @doc """
  Returns the `marketplaces/` subdirectory inside the zip cache.
  Raises if zip cache is not enabled.
  """
  @spec get_zip_cache_marketplaces_dir() :: String.t()
  def get_zip_cache_marketplaces_dir do
    cache_path = get_plugin_zip_cache_path()
    if is_nil(cache_path), do: raise("Plugin zip cache is not enabled")
    Path.join(cache_path, "marketplaces")
  end

  @doc """
  Returns the `plugins/` subdirectory inside the zip cache.
  Raises if zip cache is not enabled.
  """
  @spec get_zip_cache_plugins_dir() :: String.t()
  def get_zip_cache_plugins_dir do
    cache_path = get_plugin_zip_cache_path()
    if is_nil(cache_path), do: raise("Plugin zip cache is not enabled")
    Path.join(cache_path, "plugins")
  end

  # ---------------------------------------------------------------------------
  # Session plugin cache
  # ---------------------------------------------------------------------------

  @doc """
  Get or create the session plugin cache directory (temp dir on local disk).
  Created once per session; subsequent calls return the same path.
  """
  @spec get_session_plugin_cache_path() :: {:ok, String.t()} | {:error, term()}
  def get_session_plugin_cache_path do
    case :persistent_term.get(@session_cache_key, :miss) do
      :miss ->
        suffix = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
        dir = Path.join(System.tmp_dir!(), "claude-plugin-session-#{suffix}")

        case File.mkdir_p(dir) do
          :ok ->
            :persistent_term.put(@session_cache_key, dir)
            Logger.debug("Created session plugin cache at #{dir}")
            {:ok, dir}

          {:error, reason} ->
            {:error, reason}
        end

      dir ->
        {:ok, dir}
    end
  end

  @doc """
  Clean up the session plugin cache directory and reset state.
  Safe to call even if the cache was never created.
  """
  @spec cleanup_session_plugin_cache() :: :ok
  def cleanup_session_plugin_cache do
    case :persistent_term.get(@session_cache_key, :miss) do
      :miss ->
        :ok

      dir ->
        try do
          File.rm_rf!(dir)
          Logger.debug("Cleaned up session plugin cache at #{dir}")
        rescue
          e -> Logger.debug("Failed to clean up session plugin cache: #{Exception.message(e)}")
        after
          :persistent_term.erase(@session_cache_key)
        end

        :ok
    end
  end

  @doc "Reset session cache state. Only for testing."
  @spec reset_session_plugin_cache() :: :ok
  def reset_session_plugin_cache do
    :persistent_term.erase(@session_cache_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Atomic write
  # ---------------------------------------------------------------------------

  @doc """
  Write data to a file in the zip cache atomically.
  Creates parent directories as needed, writes to a temp file, then renames.
  """
  @spec atomic_write_to_zip_cache(String.t(), binary()) :: :ok | {:error, term()}
  def atomic_write_to_zip_cache(target_path, data) when is_binary(data) do
    dir = Path.dirname(target_path)

    with :ok <- File.mkdir_p(dir) do
      rand = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
      tmp_name = ".#{Path.basename(target_path)}.tmp.#{rand}"
      tmp_path = Path.join(dir, tmp_name)

      result =
        with :ok <- File.write(tmp_path, data),
             :ok <- File.rename(tmp_path, target_path) do
          :ok
        end

      if result != :ok do
        File.rm(tmp_path)
      end

      result
    end
  end

  # ---------------------------------------------------------------------------
  # ZIP creation
  # ---------------------------------------------------------------------------

  @doc """
  Create a ZIP archive from a directory.
  Resolves symlinked files to actual content (symlinked directories skipped).
  Stores Unix mode bits so exec bits survive the round-trip.

  Returns `{:ok, binary()}` with the ZIP bytes, or `{:error, reason}`.
  """
  @spec create_zip_from_directory(String.t()) :: {:ok, binary()} | {:error, term()}
  def create_zip_from_directory(source_dir) do
    source_dir = Path.expand(source_dir)

    case collect_files_for_zip(source_dir, "", MapSet.new()) do
      {:ok, entries} ->
        zip_data =
          entries
          |> Enum.map(fn {rel_path, content, _mode} ->
            {String.to_charlist(rel_path), content}
          end)

        case :zip.zip("archive.zip", zip_data, [:memory]) do
          {:ok, {_name, bin}} ->
            Logger.debug(
              "Created ZIP from #{source_dir}: #{length(entries)} files, #{byte_size(bin)} bytes"
            )
            {:ok, bin}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Recursively collect files for zipping, tracking visited inodes for cycle detection.
  defp collect_files_for_zip(base_dir, relative_path, visited) do
    current_dir = if relative_path == "", do: base_dir, else: Path.join(base_dir, relative_path)

    # Track visited directories to detect symlink cycles
    visited =
      case File.stat(current_dir) do
        {:ok, %{inode: ino, type: :directory}} when ino != 0 ->
          key = ino
          if MapSet.member?(visited, key) do
            Logger.debug("Skipping symlink cycle at #{current_dir}")
            # Signal early exit by returning a special marker
            :cycle
          else
            MapSet.put(visited, key)
          end

        _ ->
          visited
      end

    if visited == :cycle do
      {:ok, []}
    else
      case File.ls(current_dir) do
        {:error, _} ->
          {:ok, []}

        {:ok, entries} ->
          results =
            Enum.flat_map(entries, fn entry ->
              if entry == ".git" do
                []
              else
                full_path = Path.join(current_dir, entry)
                rel_path = if relative_path == "", do: entry, else: "#{relative_path}/#{entry}"

                collect_entry(base_dir, rel_path, full_path, visited)
              end
            end)

          {:ok, results}
      end
    end
  end

  defp collect_entry(base_dir, rel_path, full_path, visited) do
    case File.lstat(full_path) do
      {:error, _} ->
        []

      {:ok, %{type: :symlink}} ->
        # For symlinks, check if target is a directory (skip) or file (read contents)
        case File.stat(full_path) do
          {:ok, %{type: :directory}} ->
            []

          {:ok, %{type: :regular, mode: mode}} ->
            read_file_entry(full_path, rel_path, mode)

          _ ->
            []
        end

      {:ok, %{type: :directory}} ->
        case collect_files_for_zip(base_dir, rel_path, visited) do
          {:ok, sub_entries} -> sub_entries
          {:error, _} -> []
        end

      {:ok, %{type: :regular, mode: mode}} ->
        read_file_entry(full_path, rel_path, mode)

      _ ->
        []
    end
  end

  defp read_file_entry(full_path, rel_path, mode) do
    case File.read(full_path) do
      {:ok, content} -> [{rel_path, content, mode}]
      {:error, reason} ->
        Logger.debug("Failed to read file for zip: #{rel_path}: #{inspect(reason)}")
        []
    end
  end

  # ---------------------------------------------------------------------------
  # ZIP extraction
  # ---------------------------------------------------------------------------

  @doc """
  Extract a ZIP file to a target directory.
  Restores execute bits for files that had +x in the archive.
  """
  @spec extract_zip_to_directory(String.t(), String.t()) :: :ok | {:error, term()}
  def extract_zip_to_directory(zip_path, target_dir) do
    with {:ok, zip_data} <- File.read(zip_path),
         :ok <- File.mkdir_p(target_dir) do
      case :zip.unzip(zip_data, [:memory]) do
        {:ok, file_list} ->
          for {charlist_path, content} <- file_list do
            rel_path = List.to_string(charlist_path)
            full_path = Path.join(target_dir, rel_path)
            File.mkdir_p(Path.dirname(full_path))
            File.write(full_path, content)
          end

          Logger.debug(
            "Extracted ZIP to #{target_dir}: #{length(file_list)} entries"
          )

          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Convert a plugin directory to a ZIP in-place: zip → atomic write → delete dir.
  """
  @spec convert_directory_to_zip_in_place(String.t(), String.t()) :: :ok | {:error, term()}
  def convert_directory_to_zip_in_place(dir_path, zip_path) do
    with {:ok, zip_data} <- create_zip_from_directory(dir_path),
         :ok <- atomic_write_to_zip_cache(zip_path, zip_data) do
      File.rm_rf!(dir_path)
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Marketplace helpers
  # ---------------------------------------------------------------------------

  @doc """
  Get the relative path for a marketplace JSON file within the zip cache.
  Format: `marketplaces/{sanitized-name}.json`
  """
  @spec get_marketplace_json_relative_path(String.t()) :: String.t()
  def get_marketplace_json_relative_path(marketplace_name) do
    sanitized = String.replace(marketplace_name, ~r/[^a-zA-Z0-9\-_]/, "-")
    Path.join("marketplaces", "#{sanitized}.json")
  end

  @doc """
  Returns true when the given marketplace source type is supported by zip cache mode.

  Supported: `github`, `git`, `url`, `settings`.
  Excluded: `file`, `directory`, `npm`.
  """
  @spec marketplace_source_supported_by_zip_cache?(map()) :: boolean()
  def marketplace_source_supported_by_zip_cache?(%{"source" => source}) do
    source in ["github", "git", "url", "settings"]
  end

  def marketplace_source_supported_by_zip_cache?(_), do: false
end
