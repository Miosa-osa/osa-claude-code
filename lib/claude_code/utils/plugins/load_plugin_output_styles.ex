defmodule ClaudeCode.Utils.Plugins.LoadPluginOutputStyles do
  @moduledoc """
  Load output style configurations from enabled plugins.

  Mirrors `plugins/loadPluginOutputStyles.ts`.

  Walks each enabled plugin's output-styles directory (and any additional
  paths from the manifest) and assembles `OutputStyleConfig`-compatible maps.

  The result is memoized per process via `persistent_term`; call
  `clear_plugin_output_style_cache/0` to invalidate.

  ## Returned map keys

  - `:name` — `"pluginName:styleName"`
  - `:description` — from frontmatter or first markdown heading
  - `:prompt` — markdown body (trimmed)
  - `:source` — `"plugin"`
  - `:force_for_plugin` — boolean or nil
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.WalkPluginMarkdown

  @cache_key :cc_plugin_output_styles_cache

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Load all output styles from enabled plugins. Memoized per process.
  """
  @spec load_plugin_output_styles() :: [map()]
  def load_plugin_output_styles do
    case :persistent_term.get(@cache_key, :miss) do
      :miss ->
        styles = do_load_plugin_output_styles()
        :persistent_term.put(@cache_key, styles)
        styles

      styles ->
        styles
    end
  end

  @doc "Clear the in-process output style cache."
  @spec clear_plugin_output_style_cache() :: :ok
  def clear_plugin_output_style_cache do
    :persistent_term.erase(@cache_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Loading
  # ---------------------------------------------------------------------------

  defp do_load_plugin_output_styles do
    {enabled, errors} = load_all_plugins_cache_only()

    if errors != [] do
      Logger.debug("Plugin loading errors: #{Enum.map_join(errors, ", ", &inspect/1)}")
    end

    all_styles =
      Enum.flat_map(enabled, fn plugin ->
        loaded_paths = :ets.new(:loaded_paths, [:set])
        styles = load_output_styles_for_plugin(plugin, loaded_paths)
        :ets.delete(loaded_paths)
        styles
      end)

    Logger.debug("Total plugin output styles loaded: #{length(all_styles)}")
    all_styles
  end

  defp load_output_styles_for_plugin(plugin, loaded_paths) do
    styles = []

    styles =
      if plugin[:output_styles_path] do
        try do
          loaded = load_output_styles_from_directory(plugin.output_styles_path, plugin.name, loaded_paths)

          if loaded != [] do
            Logger.debug("Loaded #{length(loaded)} output styles from plugin #{plugin.name} default directory")
          end

          styles ++ loaded
        rescue
          e ->
            Logger.debug("Failed to load output styles from plugin #{plugin.name} default directory: #{Exception.message(e)}")
            styles
        end
      else
        styles
      end

    if plugin[:output_styles_paths] do
      extra =
        Enum.flat_map(plugin.output_styles_paths, fn style_path ->
          try do
            cond do
              File.dir?(style_path) ->
                loaded = load_output_styles_from_directory(style_path, plugin.name, loaded_paths)

                if loaded != [] do
                  Logger.debug("Loaded #{length(loaded)} output styles from plugin #{plugin.name} custom path: #{style_path}")
                end

                loaded

              File.regular?(style_path) and String.ends_with?(style_path, ".md") ->
                case load_output_style_from_file(style_path, plugin.name, loaded_paths) do
                  nil -> []
                  style ->
                    Logger.debug("Loaded output style from plugin #{plugin.name} custom file: #{style_path}")
                    [style]
                end

              true ->
                []
            end
          rescue
            e ->
              Logger.debug("Failed to load output styles from plugin #{plugin.name} custom path #{style_path}: #{Exception.message(e)}")
              []
          end
        end)

      styles ++ extra
    else
      styles
    end
  end

  defp load_output_styles_from_directory(output_styles_path, plugin_name, loaded_paths) do
    result_ref = :ets.new(:styles_result, [:ordered_set])
    counter = :atomics.new(1, [])

    WalkPluginMarkdown.walk_plugin_markdown(
      output_styles_path,
      fn full_path, _namespace ->
        case load_output_style_from_file(full_path, plugin_name, loaded_paths) do
          nil -> :ok
          style ->
            idx = :atomics.add_get(counter, 1, 1)
            :ets.insert(result_ref, {idx, style})
            :ok
        end
      end,
      log_label: "output-styles"
    )

    styles = result_ref |> :ets.tab2list() |> Enum.sort() |> Enum.map(fn {_i, s} -> s end)
    :ets.delete(result_ref)
    styles
  end

  defp load_output_style_from_file(file_path, plugin_name, loaded_paths) do
    if duplicate_path?(file_path, loaded_paths) do
      nil
    else
      try do
        content = File.read!(file_path)
        {frontmatter, markdown_content} = parse_frontmatter(content, file_path)

        file_name = Path.basename(file_path, ".md")
        base_style_name = frontmatter["name"] || frontmatter[:name] || file_name
        name = "#{plugin_name}:#{base_style_name}"

        description =
          coerce_description(frontmatter["description"] || frontmatter[:description], name) ||
            extract_description_from_markdown(markdown_content, "Output style from #{plugin_name} plugin")

        force_for_plugin =
          case frontmatter["force-for-plugin"] || frontmatter[:"force-for-plugin"] do
            true -> true
            "true" -> true
            false -> false
            "false" -> false
            _ -> nil
          end

        %{
          name: name,
          description: description,
          prompt: String.trim(markdown_content),
          source: "plugin",
          force_for_plugin: force_for_plugin
        }
      rescue
        e ->
          Logger.debug("Failed to load output style from #{file_path}: #{Exception.message(e)}")
          nil
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp load_all_plugins_cache_only do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.PluginLoader) and
         function_exported?(ClaudeCode.Utils.Plugins.PluginLoader, :load_all_plugins_cache_only, 0) do
      ClaudeCode.Utils.Plugins.PluginLoader.load_all_plugins_cache_only()
    else
      {[], []}
    end
  end

  defp duplicate_path?(path, loaded_paths) do
    real_path = Path.expand(path)

    case :ets.lookup(loaded_paths, real_path) do
      [] ->
        :ets.insert(loaded_paths, {real_path, true})
        false

      _ ->
        true
    end
  end

  defp parse_frontmatter(content, _path) do
    case Regex.run(~r/\A---\n(.*?)\n---\n?(.*)\z/ms, content) do
      [_, yaml, body] ->
        frontmatter =
          case YamlElixir.read_from_string(yaml) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        {frontmatter, body}

      _ ->
        {%{}, content}
    end
  end

  defp coerce_description(nil, _), do: nil
  defp coerce_description(s, _) when is_binary(s), do: s
  defp coerce_description(_, _), do: nil

  defp extract_description_from_markdown(content, fallback) do
    case Regex.run(~r/^#+\s+(.+)/m, content) do
      [_, heading] -> String.trim(heading)
      _ ->
        case Regex.run(~r/^([^\n]{10,})/m, String.trim(content)) do
          [_, first_line] -> String.trim(first_line)
          _ -> fallback
        end
    end
  end
end
