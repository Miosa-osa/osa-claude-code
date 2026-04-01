defmodule ClaudeCode.Utils.Plugins.PluginDirectories do
  @moduledoc """
  Centralized plugin directory configuration.

  Mirrors `plugins/pluginDirectories.ts`.

  Provides the single source of truth for:
  * The primary plugins cache directory (defaults to `~/.claude/plugins` or
    `~/.claude/cowork_plugins` in cowork mode, overridable via env var).
  * Seed directories for read-only pre-baked plugin caches.
  * Per-plugin data directories (persistent across updates).
  """

  require Logger

  @plugins_dir "plugins"
  @cowork_plugins_dir "cowork_plugins"

  # ---------------------------------------------------------------------------
  # Primary plugins directory
  # ---------------------------------------------------------------------------

  @doc """
  Return the full path to the plugins directory.

  Priority:
  1. `CLAUDE_CODE_PLUGIN_CACHE_DIR` env var (explicit override, tilde-expanded)
  2. `~/.claude/cowork_plugins` when cowork mode is active
  3. `~/.claude/plugins` (default)
  """
  @spec get_plugins_directory() :: String.t()
  def get_plugins_directory do
    env_override = System.get_env("CLAUDE_CODE_PLUGIN_CACHE_DIR")

    if env_override && env_override != "" do
      expand_tilde(env_override)
    else
      base = ClaudeCode.Utils.EnvUtils.get_claude_config_home_dir()
      Path.join(base, plugins_directory_name())
    end
  end

  defp plugins_directory_name do
    cowork =
      ClaudeCode.Bootstrap.State.get_use_cowork_plugins() or
        ClaudeCode.Utils.EnvUtils.env_truthy?("CLAUDE_CODE_USE_COWORK_PLUGINS")

    if cowork, do: @cowork_plugins_dir, else: @plugins_dir
  end

  # ---------------------------------------------------------------------------
  # Seed directories
  # ---------------------------------------------------------------------------

  @doc """
  Return the list of read-only plugin seed directories, in precedence order.

  Configured via `CLAUDE_CODE_PLUGIN_SEED_DIR`.  Multiple directories may be
  separated with the platform path delimiter (`:` on Unix, `;` on Windows).

  Returns an empty list when the env var is unset.
  """
  @spec get_plugin_seed_dirs() :: [String.t()]
  def get_plugin_seed_dirs do
    raw = System.get_env("CLAUDE_CODE_PLUGIN_SEED_DIR")

    if raw && raw != "" do
      raw
      |> String.split(delimiter())
      |> Enum.filter(&(&1 != ""))
      |> Enum.map(&expand_tilde/1)
    else
      []
    end
  end

  defp delimiter do
    case :os.type() do
      {:win32, _} -> ";"
      _ -> ":"
    end
  end

  # ---------------------------------------------------------------------------
  # Per-plugin data directory
  # ---------------------------------------------------------------------------

  @doc "Return the path to the per-plugin data directory (not created)."
  @spec plugin_data_dir_path(String.t()) :: String.t()
  def plugin_data_dir_path(plugin_id) do
    Path.join([get_plugins_directory(), "data", sanitize_plugin_id(plugin_id)])
  end

  @doc """
  Return the persistent per-plugin data directory, creating it if necessary.

  Exposed to plugins as `${CLAUDE_PLUGIN_DATA}`.  Unlike the version-scoped
  install cache (`${CLAUDE_PLUGIN_ROOT}`), this directory survives plugin
  updates and is only removed on last-scope uninstall.
  """
  @spec get_plugin_data_dir(String.t()) :: String.t()
  def get_plugin_data_dir(plugin_id) do
    dir = plugin_data_dir_path(plugin_id)
    File.mkdir_p!(dir)
    dir
  end

  @doc """
  Return the size of the per-plugin data directory, or `nil` if absent/empty.

  Performs a recursive walk — intended for uninstall confirmations, not hot paths.
  """
  @spec get_plugin_data_dir_size(String.t()) ::
          {:ok, %{bytes: non_neg_integer(), human: String.t()}} | :empty
  def get_plugin_data_dir_size(plugin_id) do
    dir = plugin_data_dir_path(plugin_id)

    try do
      bytes = walk_size(dir)

      if bytes == 0 do
        :empty
      else
        {:ok, %{bytes: bytes, human: format_bytes(bytes)}}
      end
    rescue
      _ -> :empty
    end
  end

  @doc """
  Delete the per-plugin data directory.  Failure is logged but not raised —
  the uninstall itself already succeeded.
  """
  @spec delete_plugin_data_dir(String.t()) :: :ok
  def delete_plugin_data_dir(plugin_id) do
    dir = plugin_data_dir_path(plugin_id)

    case File.rm_rf(dir) do
      {:ok, _} -> :ok
      {:error, reason, path} ->
        Logger.debug("Failed to delete plugin data dir #{path}: #{inspect(reason)}")
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp sanitize_plugin_id(plugin_id) do
    Regex.replace(~r/[^a-zA-Z0-9\-_]/, plugin_id, "-")
  end

  defp expand_tilde("~/" <> rest), do: Path.join(System.user_home!(), rest)
  defp expand_tilde("~"), do: System.user_home!()
  defp expand_tilde(path), do: path

  defp walk_size(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, 0, fn name, acc ->
          full = Path.join(dir, name)

          case File.stat(full) do
            {:ok, %File.Stat{type: :directory}} ->
              acc + walk_size(full)

            {:ok, %File.Stat{size: size}} ->
              acc + size

            {:error, _} ->
              acc
          end
        end)

      {:error, _} ->
        0
    end
  end

  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_bytes(bytes) when bytes < 1_073_741_824, do: "#{Float.round(bytes / 1_048_576, 1)} MB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / 1_073_741_824, 1)} GB"
end
