defmodule ClaudeCode.Utils.Plugins.OrphanedPluginFilter do
  @moduledoc """
  Ripgrep glob exclusion patterns for orphaned plugin versions.

  Mirrors `plugins/orphanedPluginFilter.ts`.

  When plugin versions are updated, old versions are marked with a
  `.orphaned_at` file but kept on disk for 7 days (since concurrent
  sessions might still reference them). During this window, Grep/Glob
  could return files from orphaned versions, causing Claude to use
  outdated plugin code.

  We find `.orphaned_at` markers via a filesystem walk and generate
  `--glob '!<dir>/**'` patterns for their parent directories. The cache
  is warmed after `cleanup_orphaned_plugin_versions_in_background/0`
  settles disk state. Once populated, the exclusion list is frozen for
  the session unless explicitly cleared.
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginDirectories

  @orphaned_at_filename ".orphaned_at"
  @cache_key :cc_orphaned_plugin_filter_cache
  @max_depth 4

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Get ripgrep glob exclusion patterns for orphaned plugin versions.

  When `search_path` is provided, exclusions are only returned if the
  search overlaps the plugin cache directory (avoids unnecessary `--glob`
  args for searches outside the cache).

  Best-effort: returns empty list if anything goes wrong.
  """
  @spec get_glob_exclusions_for_plugin_cache(String.t() | nil) :: [String.t()]
  def get_glob_exclusions_for_plugin_cache(search_path \\ nil) do
    cache_path = Path.join(PluginDirectories.get_plugins_directory(), "cache") |> Path.expand()

    if not is_nil(search_path) and not paths_overlap?(search_path, cache_path) do
      []
    else
      case :persistent_term.get(@cache_key, :miss) do
        :miss ->
          exclusions = compute_exclusions(cache_path)
          :persistent_term.put(@cache_key, exclusions)
          exclusions

        exclusions ->
          exclusions
      end
    end
  end

  @doc "Clear the session-scoped exclusions cache."
  @spec clear_plugin_cache_exclusions() :: :ok
  def clear_plugin_cache_exclusions do
    :persistent_term.erase(@cache_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp compute_exclusions(cache_path) do
    if not File.dir?(cache_path) do
      []
    else
      try do
        cache_path
        |> find_orphaned_at_files(@max_depth)
        |> Enum.map(fn marker_path ->
          version_dir = Path.dirname(marker_path)

          rel =
            if Path.type(version_dir) == :absolute do
              Path.relative_to(version_dir, cache_path)
            else
              version_dir
            end

          # ripgrep glob patterns always use forward slashes
          posix_relative = String.replace(rel, "\\", "/")
          "!**/#{posix_relative}/**"
        end)
      rescue
        e ->
          Logger.debug("Failed to compute orphaned plugin exclusions: #{Exception.message(e)}")
          []
      end
    end
  end

  defp find_orphaned_at_files(dir, max_depth) do
    find_files_recursively(dir, @orphaned_at_filename, max_depth, 0)
  end

  defp find_files_recursively(_dir, _target, max_depth, depth) when depth > max_depth, do: []

  defp find_files_recursively(dir, target, max_depth, depth) do
    case File.ls(dir) do
      {:error, _} ->
        []

      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          full_path = Path.join(dir, entry)

          cond do
            entry == target and File.regular?(full_path) ->
              [full_path]

            File.dir?(full_path) ->
              find_files_recursively(full_path, target, max_depth, depth + 1)

            true ->
              []
          end
        end)
    end
  end

  @doc false
  @spec paths_overlap?(String.t(), String.t()) :: boolean()
  def paths_overlap?(a, b) do
    na = normalize_for_compare(a)
    nb = normalize_for_compare(b)

    na == nb or
      na == "/" or
      nb == "/" or
      String.starts_with?(na, nb <> "/") or
      String.starts_with?(nb, na <> "/")
  end

  defp normalize_for_compare(path) do
    expanded = Path.expand(path)

    case :os.type() do
      {:win32, _} -> String.downcase(expanded)
      _ -> expanded
    end
  end
end
