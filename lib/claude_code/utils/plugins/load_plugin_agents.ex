defmodule ClaudeCode.Utils.Plugins.LoadPluginAgents do
  @moduledoc """
  Load agent definitions from enabled plugins.

  Mirrors `plugins/loadPluginAgents.ts`.

  Walks each enabled plugin's agents directory (and any additional paths
  from the manifest) and assembles `AgentDefinition`-compatible maps.

  Variable substitution (`${CLAUDE_PLUGIN_ROOT}`, `${user_config.X}`) is
  applied to the system prompt at load time.

  The result is memoized per process via `persistent_term`; call
  `clear_plugin_agent_cache/0` to invalidate.

  ## Frontmatter fields parsed

  - `name` — agent type suffix (default: filename without .md)
  - `description` / `when-to-use` — when-to-use hint
  - `tools` — allowed tool list
  - `disallowedTools` — denied tool list
  - `skills` — skill tool list
  - `color` — agent color name
  - `model` — model identifier or "inherit"
  - `background` — boolean flag
  - `memory` — scope: user | project | local
  - `isolation` — "worktree"
  - `effort` — effort level
  - `maxTurns` — positive integer

  Fields `permissionMode`, `hooks`, `mcpServers` are intentionally ignored
  for plugin agents (use `.claude/agents/` for that level of control).
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginOptionsStorage
  alias ClaudeCode.Utils.Plugins.WalkPluginMarkdown

  @cache_key :cc_plugin_agents_cache
  @valid_memory_scopes ~w(user project local)
  @ignored_fields ~w(permissionMode hooks mcpServers)

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Load all agents from enabled plugins. Memoized per process.
  """
  @spec load_plugin_agents() :: [map()]
  def load_plugin_agents do
    case :persistent_term.get(@cache_key, :miss) do
      :miss ->
        agents = do_load_plugin_agents()
        :persistent_term.put(@cache_key, agents)
        agents

      agents ->
        agents
    end
  end

  @doc "Clear the in-process agent cache."
  @spec clear_plugin_agent_cache() :: :ok
  def clear_plugin_agent_cache do
    :persistent_term.erase(@cache_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Loading
  # ---------------------------------------------------------------------------

  defp do_load_plugin_agents do
    {enabled, errors} = load_all_plugins_cache_only()

    if errors != [] do
      Logger.debug("Plugin loading errors: #{Enum.map_join(errors, ", ", &inspect/1)}")
    end

    enabled
    |> Task.async_stream(
      fn plugin ->
        loaded_paths = :ets.new(:loaded_paths, [:set])
        agents = load_agents_for_plugin(plugin, loaded_paths)
        :ets.delete(loaded_paths)
        agents
      end,
      max_concurrency: 8,
      timeout: 30_000
    )
    |> Enum.flat_map(fn
      {:ok, agents} -> agents
      {:exit, reason} ->
        Logger.debug("Agent load task failed: #{inspect(reason)}")
        []
    end)
    |> tap(fn all ->
      Logger.debug("Total plugin agents loaded: #{length(all)}")
    end)
  end

  defp load_agents_for_plugin(plugin, loaded_paths) do
    agents = []

    agents =
      if plugin[:agents_path] do
        try do
          loaded = load_agents_from_directory(
            plugin.agents_path,
            plugin.name,
            plugin.source,
            plugin.path,
            plugin.manifest,
            loaded_paths
          )

          if loaded != [] do
            Logger.debug("Loaded #{length(loaded)} agents from plugin #{plugin.name} default directory")
          end

          agents ++ loaded
        rescue
          e ->
            Logger.debug("Failed to load agents from plugin #{plugin.name} default directory: #{Exception.message(e)}")
            agents
        end
      else
        agents
      end

    if plugin[:agents_paths] do
      extra =
        plugin.agents_paths
        |> Task.async_stream(
          fn agent_path ->
            try do
              cond do
                File.dir?(agent_path) ->
                  loaded = load_agents_from_directory(
                    agent_path,
                    plugin.name,
                    plugin.source,
                    plugin.path,
                    plugin.manifest,
                    loaded_paths
                  )

                  if loaded != [] do
                    Logger.debug("Loaded #{length(loaded)} agents from plugin #{plugin.name} custom path: #{agent_path}")
                  end

                  loaded

                File.regular?(agent_path) and String.ends_with?(agent_path, ".md") ->
                  case load_agent_from_file(agent_path, plugin.name, [], plugin.source, plugin.path, plugin.manifest, loaded_paths) do
                    nil -> []
                    agent ->
                      Logger.debug("Loaded agent from plugin #{plugin.name} custom file: #{agent_path}")
                      [agent]
                  end

                true ->
                  []
              end
            rescue
              e ->
                Logger.debug("Failed to load agents from plugin #{plugin.name} custom path #{agent_path}: #{Exception.message(e)}")
                []
            end
          end,
          max_concurrency: 8,
          timeout: 30_000
        )
        |> Enum.flat_map(fn
          {:ok, list} -> list
          _ -> []
        end)

      agents ++ extra
    else
      agents
    end
  end

  defp load_agents_from_directory(agents_path, plugin_name, source_name, plugin_path, manifest, loaded_paths) do
    agents_ref = :atomics.new(1, [])
    result_ref = :ets.new(:agents_result, [:ordered_set])

    WalkPluginMarkdown.walk_plugin_markdown(
      agents_path,
      fn full_path, namespace ->
        case load_agent_from_file(full_path, plugin_name, namespace, source_name, plugin_path, manifest, loaded_paths) do
          nil -> :ok
          agent ->
            idx = :atomics.add_get(agents_ref, 1, 1)
            :ets.insert(result_ref, {idx, agent})
            :ok
        end
      end,
      log_label: "agents"
    )

    agents = result_ref |> :ets.tab2list() |> Enum.sort() |> Enum.map(fn {_i, a} -> a end)
    :ets.delete(result_ref)
    agents
  end

  defp load_agent_from_file(file_path, plugin_name, namespace, source_name, plugin_path, manifest, loaded_paths) do
    if duplicate_path?(file_path, loaded_paths) do
      nil
    else
      try do
        content = File.read!(file_path)
        {frontmatter, markdown_content} = parse_frontmatter(content, file_path)

        base_agent_name =
          (frontmatter["name"] || frontmatter[:name]) ||
            Path.basename(file_path) |> String.replace_suffix(".md", "")

        name_parts = [plugin_name | namespace] ++ [base_agent_name]
        agent_type = Enum.join(name_parts, ":")

        when_to_use =
          coerce_description(frontmatter["description"] || frontmatter[:description], agent_type) ||
            coerce_description(frontmatter["when-to-use"] || frontmatter[:"when-to-use"], agent_type) ||
            "Agent from #{plugin_name} plugin"

        tools = parse_tools_from_frontmatter(frontmatter["tools"] || frontmatter[:tools])
        skills = parse_tools_from_frontmatter(frontmatter["skills"] || frontmatter[:skills])
        color = frontmatter["color"] || frontmatter[:color]

        model =
          case frontmatter["model"] || frontmatter[:model] do
            nil -> nil
            raw when is_binary(raw) ->
              trimmed = String.trim(raw)
              if trimmed == "", do: nil, else: (if String.downcase(trimmed) == "inherit", do: "inherit", else: trimmed)
            _ -> nil
          end

        background =
          case frontmatter["background"] || frontmatter[:background] do
            "true" -> true
            true -> true
            _ -> nil
          end

        system_prompt =
          markdown_content
          |> String.trim()
          |> then(fn p ->
            PluginOptionsStorage.substitute_plugin_variables(p, %{
              "path" => plugin_path,
              "source" => source_name
            })
          end)
          |> then(fn p ->
            user_config = manifest[:user_config] || manifest["userConfig"]

            if user_config do
              PluginOptionsStorage.substitute_user_config_in_content(
                p,
                PluginOptionsStorage.load_plugin_options(source_name),
                user_config
              )
            else
              p
            end
          end)

        memory =
          case frontmatter["memory"] || frontmatter[:memory] do
            raw when is_binary(raw) ->
              if raw in @valid_memory_scopes, do: raw, else: nil
            _ -> nil
          end

        if memory == nil and (frontmatter["memory"] || frontmatter[:memory]) != nil do
          Logger.debug("Plugin agent file #{file_path} has invalid memory value '#{frontmatter["memory"]}'. Valid options: #{Enum.join(@valid_memory_scopes, ", ")}")
        end

        isolation =
          case frontmatter["isolation"] || frontmatter[:isolation] do
            "worktree" -> "worktree"
            _ -> nil
          end

        effort =
          case frontmatter["effort"] || frontmatter[:effort] do
            nil -> nil
            raw -> parse_effort_value(raw)
          end

        max_turns =
          case frontmatter["maxTurns"] || frontmatter[:max_turns] do
            nil -> nil
            raw -> parse_positive_int(raw)
          end

        disallowed_tools =
          case frontmatter["disallowedTools"] || frontmatter[:disallowed_tools] do
            nil -> nil
            raw -> parse_tools_from_frontmatter(raw)
          end

        for field <- @ignored_fields do
          if Map.has_key?(frontmatter, field) or Map.has_key?(frontmatter, String.to_atom(field)) do
            Logger.debug("Plugin agent file #{file_path} sets #{field}, which is ignored for plugin agents.")
          end
        end

        agent =
          %{
            agent_type: agent_type,
            when_to_use: when_to_use,
            system_prompt: system_prompt,
            source: "plugin",
            color: color,
            model: model,
            filename: base_agent_name,
            plugin: source_name
          }
          |> maybe_put(:tools, tools)
          |> maybe_put(:disallowed_tools, disallowed_tools)
          |> maybe_put(:skills, skills)
          |> maybe_put(:background, background)
          |> maybe_put(:memory, memory)
          |> maybe_put(:isolation, isolation)
          |> maybe_put(:effort, effort)
          |> maybe_put(:max_turns, max_turns)

        agent
      rescue
        e ->
          Logger.debug("Failed to load agent from #{file_path}: #{Exception.message(e)}")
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

  defp parse_tools_from_frontmatter(nil), do: nil
  defp parse_tools_from_frontmatter(tools) when is_list(tools), do: tools
  defp parse_tools_from_frontmatter(tools) when is_binary(tools) do
    tools |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end
  defp parse_tools_from_frontmatter(_), do: nil

  defp parse_effort_value(nil), do: nil
  defp parse_effort_value(v) when is_binary(v) do
    valid = ~w(auto low medium high)
    if v in valid, do: v, else: nil
  end
  defp parse_effort_value(v) when is_integer(v) and v > 0, do: v
  defp parse_effort_value(_), do: nil

  defp parse_positive_int(v) when is_integer(v) and v > 0, do: v
  defp parse_positive_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end
  defp parse_positive_int(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
