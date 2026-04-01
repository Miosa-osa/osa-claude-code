defmodule ClaudeCode.Utils.Plugins.PluginVersioning do
  @moduledoc """
  Plugin version calculation utilities.

  Mirrors `plugins/pluginVersioning.ts`.

  Handles version string calculation for plugins from various sources.
  Versions drive versioned cache paths and update detection.

  Version sources (in order of priority):
  1. Explicit version from `plugin.json`
  2. Provided version (typically from marketplace entry)
  3. Pre-resolved git commit SHA (passed by caller for git-subdir sources
     whose ephemeral clone is discarded before this call)
  4. Git commit SHA extracted from the install path via `git rev-parse HEAD`
  5. `"unknown"` as a last resort
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Version calculation
  # ---------------------------------------------------------------------------

  @doc """
  Calculate the version for a plugin based on its source.

  Parameters:
  - `plugin_id` — Plugin identifier (e.g. `"plugin@marketplace"`)
  - `source` — Plugin source map or string (used for git-subdir path hashing)
  - `manifest` — Optional plugin manifest map with a `"version"` key
  - `install_path` — Optional path to installed plugin (for git SHA extraction)
  - `provided_version` — Optional version from marketplace entry or caller
  - `git_commit_sha` — Optional pre-resolved git SHA (for sources like
    git-subdir where the clone is discarded before we can read its `.git`)

  Returns a version string: semver, short SHA, or `"unknown"`.
  """
  @spec calculate_plugin_version(
          String.t(),
          term(),
          map() | nil,
          String.t() | nil,
          String.t() | nil,
          String.t() | nil
        ) :: String.t()
  def calculate_plugin_version(
        plugin_id,
        source,
        manifest \\ nil,
        install_path \\ nil,
        provided_version \\ nil,
        git_commit_sha \\ nil
      )
      when is_binary(plugin_id) do

    # 1. Explicit version from plugin.json
    manifest_version = manifest && (Map.get(manifest, "version") || Map.get(manifest, :version))
    if manifest_version && manifest_version != "" do
      Logger.debug("Using manifest version for #{plugin_id}: #{manifest_version}")
      manifest_version
    else
      # 2. Provided version (from marketplace entry)
      if provided_version && provided_version != "" do
        Logger.debug("Using provided version for #{plugin_id}: #{provided_version}")
        provided_version
      else
        # 3. Pre-resolved git SHA from caller
        if git_commit_sha && git_commit_sha != "" do
          version_from_sha(plugin_id, source, git_commit_sha)
        else
          # 4. Git SHA from install path
          case install_path && get_git_commit_sha(install_path) do
            sha when is_binary(sha) and sha != "" ->
              short_sha = String.slice(sha, 0, 12)
              Logger.debug("Using git SHA for #{plugin_id}: #{short_sha}")
              short_sha

            _ ->
              # 5. Unknown
              Logger.debug("No version found for #{plugin_id}, using 'unknown'")
              "unknown"
          end
        end
      end
    end
  end

  defp version_from_sha(plugin_id, source, sha) do
    short_sha = String.slice(sha, 0, 12)

    is_git_subdir =
      is_map(source) and
        (Map.get(source, "source") == "git-subdir" or Map.get(source, :source) == :"git-subdir")

    if is_git_subdir do
      # For git-subdir: encode the subdir path in the version so cache keys
      # differ when the monorepo SHA is the same but the path changed.
      # Normalization: backslash→/, strip leading ./, strip trailing /, then sha256[:8].
      raw_path = Map.get(source, "path") || Map.get(source, :path) || ""

      norm_path =
        raw_path
        |> String.replace("\\", "/")
        |> String.replace_prefix("./", "")
        |> String.trim_trailing("/")

      path_hash =
        :crypto.hash(:sha256, norm_path)
        |> Base.encode16(case: :lower)
        |> String.slice(0, 8)

      v = "#{short_sha}-#{path_hash}"
      Logger.debug("Using git-subdir SHA+path version for #{plugin_id}: #{v} (path=#{norm_path})")
      v
    else
      Logger.debug("Using pre-resolved git SHA for #{plugin_id}: #{short_sha}")
      short_sha
    end
  end

  # ---------------------------------------------------------------------------
  # Git SHA extraction
  # ---------------------------------------------------------------------------

  @doc """
  Get the git commit SHA for a directory by running `git rev-parse HEAD`.

  Returns the full 40-char SHA, or `nil` if the directory is not a git repo
  or git is unavailable.
  """
  @spec get_git_commit_sha(String.t()) :: String.t() | nil
  def get_git_commit_sha(dir_path) when is_binary(dir_path) do
    case System.cmd("git", ["rev-parse", "HEAD"], cd: dir_path, stderr_to_stdout: false) do
      {sha, 0} ->
        trimmed = String.trim(sha)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # ---------------------------------------------------------------------------
  # Versioned path helpers
  # ---------------------------------------------------------------------------

  @doc """
  Extract the version component from a versioned plugin cache path.

  Given a path like `~/.claude/plugins/cache/marketplace/plugin/1.0.0`,
  returns `"1.0.0"`. Returns `nil` if the path does not match the versioned
  format.
  """
  @spec get_version_from_path(String.t()) :: String.t() | nil
  def get_version_from_path(install_path) when is_binary(install_path) do
    # Versioned paths have format: .../plugins/cache/{marketplace}/{plugin}/{version}
    parts =
      install_path
      |> Path.split()
      |> Enum.reject(&(&1 == ""))

    # Find the index of 'cache' that is directly after 'plugins'
    cache_index =
      parts
      |> Enum.with_index()
      |> Enum.find_index(fn {part, i} ->
        part == "cache" and i > 0 and Enum.at(parts, i - 1) == "plugins"
      end)

    case cache_index do
      nil ->
        nil

      idx ->
        components_after_cache = Enum.drop(parts, idx + 1)

        if length(components_after_cache) >= 3 do
          Enum.at(components_after_cache, 2)
        else
          nil
        end
    end
  end

  @doc "True if `path` follows the versioned plugin cache structure."
  @spec versioned_path?(String.t()) :: boolean()
  def versioned_path?(path) when is_binary(path) do
    get_version_from_path(path) != nil
  end
end
