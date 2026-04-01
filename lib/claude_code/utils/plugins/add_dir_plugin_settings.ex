defmodule ClaudeCode.Utils.Plugins.AddDirPluginSettings do
  @moduledoc """
  Plugin-related settings from `--add-dir` directories.

  Mirrors `plugins/addDirPluginSettings.ts`.

  Reads `enabledPlugins` and `extraKnownMarketplaces` from settings files in
  directories passed via `--add-dir`. These have the LOWEST priority — callers
  must spread standard settings on top so that user/project/local/flag/policy
  sources all override.

  Within each directory, `settings.local.json` is processed after
  `settings.json` (local wins within that dir). Across directories, later
  CLI-order wins on conflict.
  """

  alias ClaudeCode.Utils.Settings.Settings

  @settings_files ["settings.json", "settings.local.json"]

  @doc """
  Return a merged map of `enabledPlugins` from all `--add-dir` directories.

  Lowest priority — callers must spread standard settings on top.
  """
  @spec get_add_dir_enabled_plugins() :: map()
  def get_add_dir_enabled_plugins do
    get_add_dir_dirs()
    |> Enum.reduce(%{}, fn dir, acc ->
      Enum.reduce(@settings_files, acc, fn file, inner_acc ->
        path = Path.join([dir, ".claude", file])

        case Settings.parse_settings_file(path) do
          {:ok, %{"enabledPlugins" => plugins}} when is_map(plugins) ->
            Map.merge(inner_acc, plugins)

          {:ok, %{enabled_plugins: plugins}} when is_map(plugins) ->
            Map.merge(inner_acc, plugins)

          _ ->
            inner_acc
        end
      end)
    end)
  end

  @doc """
  Return a merged map of `extraKnownMarketplaces` from all `--add-dir` directories.

  Same priority rules as `get_add_dir_enabled_plugins/0`.
  """
  @spec get_add_dir_extra_marketplaces() :: map()
  def get_add_dir_extra_marketplaces do
    get_add_dir_dirs()
    |> Enum.reduce(%{}, fn dir, acc ->
      Enum.reduce(@settings_files, acc, fn file, inner_acc ->
        path = Path.join([dir, ".claude", file])

        case Settings.parse_settings_file(path) do
          {:ok, %{"extraKnownMarketplaces" => marketplaces}} when is_map(marketplaces) ->
            Map.merge(inner_acc, marketplaces)

          {:ok, %{extra_known_marketplaces: marketplaces}} when is_map(marketplaces) ->
            Map.merge(inner_acc, marketplaces)

          _ ->
            inner_acc
        end
      end)
    end)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp get_add_dir_dirs do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
         function_exported?(ClaudeCode.Bootstrap.State, :get_additional_directories_for_claude_md, 0) do
      ClaudeCode.Bootstrap.State.get_additional_directories_for_claude_md()
    else
      []
    end
  end
end
