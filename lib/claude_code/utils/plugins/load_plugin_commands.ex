defmodule ClaudeCode.Utils.Plugins.LoadPluginCommands do
  @moduledoc """
  Load slash commands and skills from enabled plugins.

  Mirrors `plugins/loadPluginCommands.ts`.

  Walks each enabled plugin's commands directory (and any additional paths
  from the manifest) and assembles Command-compatible maps. Also loads
  skills from `skillsPath`/`skillsPaths`.

  Variable substitution (`${CLAUDE_PLUGIN_ROOT}`, `${CLAUDE_PLUGIN_DATA}`,
  `${user_config.X}`, `${CLAUDE_SKILL_DIR}`, `${CLAUDE_SESSION_ID}`) is
  applied at prompt-render time (via a closure stored in the map).

  The result is memoized per process via `persistent_term`; call
  `clear_plugin_command_cache/0` or `clear_plugin_skills_cache/0` to
  invalidate.

  ## Frontmatter fields parsed

  - `name` — display name override
  - `description` — command description
  - `allowed-tools` — comma-separated or list of tool names
  - `argument-hint` — hint for argument input
  - `arguments` — argument name list
  - `when_to_use` — usage guidance
  - `version` — string version tag
  - `model` — model alias or identifier (NOT "inherit")
  - `effort` — effort level or integer
  - `disable-model-invocation` — boolean
  - `user-invocable` — boolean (default: true)
  - `shell` — shell invocation config
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginOptionsStorage
  alias ClaudeCode.Utils.Plugins.WalkPluginMarkdown

  @commands_cache_key :cc_plugin_commands_cache
  @skills_cache_key :cc_plugin_skills_cache

  # ---------------------------------------------------------------------------
  # Public API — commands
  # ---------------------------------------------------------------------------

  @doc """
  Load all slash commands from enabled plugins. Memoized per process.
  """
  @spec get_plugin_commands() :: [map()]
  def get_plugin_commands do
    case :persistent_term.get(@commands_cache_key, :miss) do
      :miss ->
        commands = do_get_plugin_commands()
        :persistent_term.put(@commands_cache_key, commands)
        commands

      commands ->
        commands
    end
  end

  @doc "Clear the in-process command cache."
  @spec clear_plugin_command_cache() :: :ok
  def clear_plugin_command_cache do
    :persistent_term.erase(@commands_cache_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Public API — skills
  # ---------------------------------------------------------------------------

  @doc """
  Load all skills from enabled plugins. Memoized per process.
  """
  @spec get_plugin_skills() :: [map()]
  def get_plugin_skills do
    case :persistent_term.get(@skills_cache_key, :miss) do
      :miss ->
        skills = do_get_plugin_skills()
        :persistent_term.put(@skills_cache_key, skills)
        skills

      skills ->
        skills
    end
  end

  @doc "Clear the in-process skill cache."
  @spec clear_plugin_skills_cache() :: :ok
  def clear_plugin_skills_cache do
    :persistent_term.erase(@skills_cache_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Commands loading
  # ---------------------------------------------------------------------------

  defp do_get_plugin_commands do
    if bare_mode?() and inline_plugins_empty?() do
      []
    else
      {enabled, errors} = load_all_plugins_cache_only()

      if errors != [] do
        Logger.debug("Plugin loading errors: #{Enum.map_join(errors, ", ", &inspect/1)}")
      end

      all_commands =
        enabled
        |> Task.async_stream(
          fn plugin ->
            loaded_paths = :ets.new(:loaded_paths, [:set])
            commands = load_commands_for_plugin(plugin, loaded_paths)
            :ets.delete(loaded_paths)
            commands
          end,
          max_concurrency: 8,
          timeout: 60_000
        )
        |> Enum.flat_map(fn
          {:ok, cmds} -> cmds
          _ -> []
        end)

      Logger.debug("Total plugin commands loaded: #{length(all_commands)}")
      all_commands
    end
  end

  defp load_commands_for_plugin(plugin, loaded_paths) do
    commands = []

    commands =
      if plugin[:commands_path] do
        try do
          loaded = load_commands_from_directory(
            plugin.commands_path,
            plugin.name,
            plugin.source,
            plugin.manifest,
            plugin.path,
            false,
            loaded_paths
          )

          if loaded != [] do
            Logger.debug("Loaded #{length(loaded)} commands from plugin #{plugin.name} default directory")
          end

          commands ++ loaded
        rescue
          e ->
            Logger.debug("Failed to load commands from plugin #{plugin.name} default directory: #{Exception.message(e)}")
            commands
        end
      else
        commands
      end

    commands =
      if plugin[:commands_paths] do
        extra =
          plugin.commands_paths
          |> Task.async_stream(
            fn cmd_path ->
              try do
                cond do
                  File.dir?(cmd_path) ->
                    loaded = load_commands_from_directory(
                      cmd_path,
                      plugin.name,
                      plugin.source,
                      plugin.manifest,
                      plugin.path,
                      false,
                      loaded_paths
                    )

                    if loaded == [] do
                      Logger.debug("Warning: No commands found in plugin #{plugin.name} custom directory: #{cmd_path}.")
                    else
                      Logger.debug("Loaded #{length(loaded)} commands from plugin #{plugin.name} custom path: #{cmd_path}")
                    end

                    loaded

                  File.regular?(cmd_path) and String.ends_with?(cmd_path, ".md") ->
                    load_single_command_file(cmd_path, plugin, loaded_paths)

                  true ->
                    []
                end
              rescue
                e ->
                  Logger.debug("Failed to load commands from plugin #{plugin.name} custom path #{cmd_path}: #{Exception.message(e)}")
                  []
              end
            end,
            max_concurrency: 8,
            timeout: 30_000
          )
          |> Enum.flat_map(fn
            {:ok, cmds} -> cmds
            _ -> []
          end)

        commands ++ extra
      else
        commands
      end

    # Inline content commands from commandsMetadata
    if plugin[:commands_metadata] do
      inline_cmds =
        plugin.commands_metadata
        |> Enum.filter(fn {_name, meta} ->
          Map.get(meta, :content) != nil and Map.get(meta, :source) == nil
        end)
        |> Enum.flat_map(fn {name, meta} ->
          try do
            content = meta.content
            {frontmatter, markdown_content} = parse_frontmatter(content, "<inline:#{plugin.name}:#{name}>")

            final_frontmatter =
              frontmatter
              |> maybe_merge("description", meta[:description])
              |> maybe_merge("argument-hint", meta[:argument_hint])
              |> maybe_merge("model", meta[:model])
              |> maybe_merge("allowed-tools", meta[:allowed_tools] && Enum.join(meta.allowed_tools, ","))

            command_name = "#{plugin.name}:#{name}"

            case create_plugin_command(command_name, "<inline:#{command_name}>", plugin.path,
                   final_frontmatter, markdown_content, plugin.source, plugin.manifest, plugin.path, false) do
              nil -> []
              cmd ->
                Logger.debug("Loaded inline content command from plugin #{plugin.name}: #{command_name}")
                [cmd]
            end
          rescue
            e ->
              Logger.debug("Failed to load inline content command #{name} from plugin #{plugin.name}: #{Exception.message(e)}")
              []
          end
        end)

      commands ++ inline_cmds
    else
      commands
    end
  end

  defp load_single_command_file(cmd_path, plugin, loaded_paths) do
    if duplicate_path?(cmd_path, loaded_paths) do
      []
    else
      content = File.read!(cmd_path)
      {frontmatter, markdown_content} = parse_frontmatter(content, cmd_path)

      # Check commandsMetadata for this file path
      {command_name, final_frontmatter} =
        if plugin[:commands_metadata] do
          Enum.find_value(plugin.commands_metadata, fn {name, metadata} ->
            source = Map.get(metadata, :source)

            if source do
              full_meta_path = Path.join(plugin.path, source)

              if cmd_path == full_meta_path do
                override_fm =
                  frontmatter
                  |> maybe_merge("description", metadata[:description])
                  |> maybe_merge("argument-hint", metadata[:argument_hint])
                  |> maybe_merge("model", metadata[:model])
                  |> maybe_merge("allowed-tools", metadata[:allowed_tools] && Enum.join(metadata.allowed_tools, ","))

                {"#{plugin.name}:#{name}", override_fm}
              end
            end
          end) || {"#{plugin.name}:#{Path.basename(cmd_path, ".md")}", frontmatter}
        else
          {"#{plugin.name}:#{Path.basename(cmd_path, ".md")}", frontmatter}
        end

      case create_plugin_command(command_name, cmd_path, Path.dirname(cmd_path),
             final_frontmatter, markdown_content, plugin.source, plugin.manifest, plugin.path, false) do
        nil -> []
        cmd ->
          Logger.debug("Loaded command from plugin #{plugin.name} custom file: #{cmd_path}")
          [cmd]
      end
    end
  end

  defp load_commands_from_directory(commands_path, plugin_name, source_name, manifest, plugin_path, is_skill_mode, loaded_paths) do
    md_files = collect_markdown_files(commands_path, commands_path, loaded_paths)
    processed = transform_plugin_skill_files(md_files)

    Enum.flat_map(processed, fn file ->
      command_name = get_command_name_from_file(file.file_path, file.base_dir, plugin_name)

      case create_plugin_command(command_name, file.file_path, file.base_dir,
             file.frontmatter, file.content, source_name, manifest, plugin_path,
             is_skill_file?(file.file_path) or is_skill_mode) do
        nil -> []
        cmd -> [cmd]
      end
    end)
  end

  defp collect_markdown_files(dir_path, base_dir, loaded_paths) do
    files_ref = :ets.new(:md_files, [:ordered_set])
    counter = :atomics.new(1, [])

    WalkPluginMarkdown.walk_plugin_markdown(
      dir_path,
      fn full_path, _namespace ->
        if not duplicate_path?(full_path, loaded_paths) do
          content = File.read!(full_path)
          {frontmatter, markdown_content} = parse_frontmatter(content, full_path)
          idx = :atomics.add_get(counter, 1, 1)
          :ets.insert(files_ref, {idx, %{file_path: full_path, base_dir: base_dir, frontmatter: frontmatter, content: markdown_content}})
        end
        :ok
      end,
      stop_at_skill_dir: true,
      log_label: "commands"
    )

    files = files_ref |> :ets.tab2list() |> Enum.sort() |> Enum.map(fn {_i, f} -> f end)
    :ets.delete(files_ref)
    files
  end

  defp transform_plugin_skill_files(files) do
    files_by_dir =
      Enum.group_by(files, fn f -> Path.dirname(f.file_path) end)

    Enum.flat_map(files_by_dir, fn {dir, dir_files} ->
      skill_files = Enum.filter(dir_files, fn f -> is_skill_file?(f.file_path) end)

      if skill_files != [] do
        if length(skill_files) > 1 do
          Logger.debug("Multiple skill files found in #{dir}, using #{Path.basename(hd(skill_files).file_path)}")
        end

        [hd(skill_files)]
      else
        dir_files
      end
    end)
  end

  defp is_skill_file?(file_path) do
    Regex.match?(~r/^skill\.md$/i, Path.basename(file_path))
  end

  defp get_command_name_from_file(file_path, base_dir, plugin_name) do
    is_skill = is_skill_file?(file_path)

    if is_skill do
      skill_dir = Path.dirname(file_path)
      parent_of_skill_dir = Path.dirname(skill_dir)
      command_base_name = Path.basename(skill_dir)

      relative_path =
        if String.starts_with?(parent_of_skill_dir, base_dir) do
          parent_of_skill_dir
          |> String.slice(String.length(base_dir)..-1//1)
          |> String.trim_leading("/")
        else
          ""
        end

      namespace = if relative_path != "", do: String.replace(relative_path, "/", ":"), else: ""

      if namespace != "",
        do: "#{plugin_name}:#{namespace}:#{command_base_name}",
        else: "#{plugin_name}:#{command_base_name}"
    else
      file_dir = Path.dirname(file_path)
      command_base_name = Path.basename(file_path, ".md")

      relative_path =
        if String.starts_with?(file_dir, base_dir) do
          file_dir
          |> String.slice(String.length(base_dir)..-1//1)
          |> String.trim_leading("/")
        else
          ""
        end

      namespace = if relative_path != "", do: String.replace(relative_path, "/", ":"), else: ""

      if namespace != "",
        do: "#{plugin_name}:#{namespace}:#{command_base_name}",
        else: "#{plugin_name}:#{command_base_name}"
    end
  end

  defp create_plugin_command(command_name, file_path, base_dir, frontmatter, content,
         source_name, manifest, plugin_path, is_skill) do
    try do
      validated_desc = coerce_description(frontmatter["description"] || frontmatter[:description], command_name)

      description =
        validated_desc ||
          extract_description_from_markdown(content, if(is_skill, do: "Plugin skill", else: "Plugin command"))

      allowed_tools =
        (frontmatter["allowed-tools"] || frontmatter[:"allowed-tools"])
        |> substitute_plugin_vars_in_tools(plugin_path, source_name)
        |> parse_tools_from_frontmatter()

      argument_hint = frontmatter["argument-hint"] || frontmatter[:"argument-hint"]
      argument_names = parse_argument_names(frontmatter["arguments"] || frontmatter[:arguments])
      when_to_use = frontmatter["when_to_use"] || frontmatter[:when_to_use]
      version = frontmatter["version"] || frontmatter[:version]
      display_name = frontmatter["name"] || frontmatter[:name]

      model =
        case frontmatter["model"] || frontmatter[:model] do
          "inherit" -> nil
          raw when is_binary(raw) -> raw
          _ -> nil
        end

      effort =
        case frontmatter["effort"] || frontmatter[:effort] do
          nil -> nil
          raw -> parse_effort_value(raw)
        end

      disable_model_invocation = parse_boolean_frontmatter(frontmatter["disable-model-invocation"])
      user_invocable_raw = frontmatter["user-invocable"] || frontmatter[:"user-invocable"]
      user_invocable = if is_nil(user_invocable_raw), do: true, else: parse_boolean_frontmatter(user_invocable_raw)

      shell = frontmatter["shell"] || frontmatter[:shell]

      %{
        type: "prompt",
        name: command_name,
        display_name: display_name || command_name,
        description: description,
        has_user_specified_description: not is_nil(validated_desc),
        allowed_tools: allowed_tools,
        argument_hint: argument_hint,
        arg_names: (if argument_names != [], do: argument_names, else: nil),
        when_to_use: when_to_use,
        version: version,
        model: model,
        effort: effort,
        disable_model_invocation: disable_model_invocation,
        user_invocable: if(is_nil(user_invocable), do: true, else: user_invocable),
        content_length: String.length(content),
        source: "plugin",
        loaded_from: if(is_skill, do: "plugin", else: nil),
        is_hidden: not (user_invocable != false),
        progress_message: if(is_skill, do: "loading", else: "running"),
        plugin_info: %{
          plugin_manifest: manifest,
          repository: source_name
        },
        # Prompt rendering closure info (stored for deferred rendering)
        _render_info: %{
          content: content,
          file_path: file_path,
          base_dir: base_dir,
          plugin_path: plugin_path,
          source_name: source_name,
          manifest: manifest,
          argument_names: argument_names,
          allowed_tools: allowed_tools,
          is_skill_mode: is_skill,
          shell: shell
        }
      }
    rescue
      e ->
        Logger.debug("Failed to create command from #{file_path}: #{Exception.message(e)}")
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # Skills loading
  # ---------------------------------------------------------------------------

  defp do_get_plugin_skills do
    if bare_mode?() and inline_plugins_empty?() do
      []
    else
      {enabled, errors} = load_all_plugins_cache_only()

      if errors != [] do
        Logger.debug("Plugin loading errors: #{Enum.map_join(errors, ", ", &inspect/1)}")
      end

      Logger.debug("getPluginSkills: Processing #{length(enabled)} enabled plugins")

      all_skills =
        enabled
        |> Task.async_stream(
          fn plugin ->
            loaded_paths = :ets.new(:loaded_paths, [:set])
            skills = load_skills_for_plugin(plugin, loaded_paths)
            :ets.delete(loaded_paths)
            skills
          end,
          max_concurrency: 8,
          timeout: 60_000
        )
        |> Enum.flat_map(fn
          {:ok, skills} -> skills
          _ -> []
        end)

      Logger.debug("Total plugin skills loaded: #{length(all_skills)}")
      all_skills
    end
  end

  defp load_skills_for_plugin(plugin, loaded_paths) do
    Logger.debug("Checking plugin #{plugin.name}: skillsPath=#{inspect(plugin[:skills_path])}")
    skills = []

    skills =
      if plugin[:skills_path] do
        Logger.debug("Attempting to load skills from plugin #{plugin.name} default skillsPath: #{plugin.skills_path}")

        try do
          loaded = load_skills_from_directory(
            plugin.skills_path,
            plugin.name,
            plugin.source,
            plugin.manifest,
            plugin.path,
            loaded_paths
          )

          Logger.debug("Loaded #{length(loaded)} skills from plugin #{plugin.name} default directory")
          skills ++ loaded
        rescue
          e ->
            Logger.debug("Failed to load skills from plugin #{plugin.name} default directory: #{Exception.message(e)}")
            skills
        end
      else
        skills
      end

    if plugin[:skills_paths] do
      extra =
        plugin.skills_paths
        |> Task.async_stream(
          fn skill_path ->
            try do
              loaded = load_skills_from_directory(
                skill_path,
                plugin.name,
                plugin.source,
                plugin.manifest,
                plugin.path,
                loaded_paths
              )

              Logger.debug("Loaded #{length(loaded)} skills from plugin #{plugin.name} custom path: #{skill_path}")
              loaded
            rescue
              e ->
                Logger.debug("Failed to load skills from plugin #{plugin.name} custom path #{skill_path}: #{Exception.message(e)}")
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

      skills ++ extra
    else
      skills
    end
  end

  defp load_skills_from_directory(skills_path, plugin_name, source_name, manifest, plugin_path, loaded_paths) do
    direct_skill_path = Path.join(skills_path, "SKILL.md")

    case File.read(direct_skill_path) do
      {:ok, direct_content} ->
        # Direct skill directory
        if duplicate_path?(direct_skill_path, loaded_paths) do
          []
        else
          {frontmatter, markdown_content} = parse_frontmatter(direct_content, direct_skill_path)
          skill_name = "#{plugin_name}:#{Path.basename(skills_path)}"

          case create_plugin_command(skill_name, direct_skill_path, Path.dirname(direct_skill_path),
                 frontmatter, markdown_content, source_name, manifest, plugin_path, true) do
            nil -> []
            skill -> [skill]
          end
        end

      {:error, :enoent} ->
        # Scan subdirectories for SKILL.md
        case File.ls(skills_path) do
          {:error, :enoent} -> []
          {:error, reason} ->
            Logger.debug("Failed to load skills from directory #{skills_path}: #{inspect(reason)}")
            []
          {:ok, entries} ->
            entries
            |> Enum.flat_map(fn entry ->
              skill_dir_path = Path.join(skills_path, entry)
              skill_file_path = Path.join(skill_dir_path, "SKILL.md")

              if File.dir?(skill_dir_path) or File.exists?(skill_dir_path) do
                case File.read(skill_file_path) do
                  {:error, :enoent} -> []
                  {:error, reason} ->
                    Logger.debug("Failed to load skill from #{skill_file_path}: #{inspect(reason)}")
                    []
                  {:ok, content} ->
                    if duplicate_path?(skill_file_path, loaded_paths) do
                      []
                    else
                      {frontmatter, markdown_content} = parse_frontmatter(content, skill_file_path)
                      skill_name = "#{plugin_name}:#{entry}"

                      case create_plugin_command(skill_name, skill_file_path, Path.dirname(skill_file_path),
                             frontmatter, markdown_content, source_name, manifest, plugin_path, true) do
                        nil -> []
                        skill -> [skill]
                      end
                    end
                end
              else
                []
              end
            end)
        end

      {:error, reason} ->
        Logger.debug("Failed to check for direct SKILL.md at #{direct_skill_path}: #{inspect(reason)}")
        []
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

  defp bare_mode? do
    System.get_env("CLAUDE_CODE_BARE_MODE") in ["1", "true"]
  end

  defp inline_plugins_empty? do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) and
         function_exported?(ClaudeCode.Bootstrap.State, :get_inline_plugins, 0) do
      ClaudeCode.Bootstrap.State.get_inline_plugins() == []
    else
      true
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

  defp substitute_plugin_vars_in_tools(nil, _, _), do: nil

  defp substitute_plugin_vars_in_tools(tools, plugin_path, source_name) when is_binary(tools) do
    PluginOptionsStorage.substitute_plugin_variables(tools, %{"path" => plugin_path, "source" => source_name})
  end

  defp substitute_plugin_vars_in_tools(tools, plugin_path, source_name) when is_list(tools) do
    Enum.map(tools, fn
      t when is_binary(t) ->
        PluginOptionsStorage.substitute_plugin_variables(t, %{"path" => plugin_path, "source" => source_name})
      t ->
        t
    end)
  end

  defp substitute_plugin_vars_in_tools(tools, _, _), do: tools

  defp parse_tools_from_frontmatter(nil), do: nil
  defp parse_tools_from_frontmatter(tools) when is_list(tools), do: tools
  defp parse_tools_from_frontmatter(tools) when is_binary(tools) do
    tools |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end
  defp parse_tools_from_frontmatter(_), do: nil

  defp parse_argument_names(nil), do: []
  defp parse_argument_names(args) when is_list(args), do: Enum.map(args, &to_string/1)
  defp parse_argument_names(args) when is_binary(args) do
    args |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end
  defp parse_argument_names(_), do: []

  defp parse_effort_value(nil), do: nil
  defp parse_effort_value(v) when is_binary(v) do
    if v in ~w(auto low medium high), do: v, else: nil
  end
  defp parse_effort_value(v) when is_integer(v) and v > 0, do: v
  defp parse_effort_value(_), do: nil

  defp parse_boolean_frontmatter(nil), do: nil
  defp parse_boolean_frontmatter(true), do: true
  defp parse_boolean_frontmatter(false), do: false
  defp parse_boolean_frontmatter("true"), do: true
  defp parse_boolean_frontmatter("false"), do: false
  defp parse_boolean_frontmatter(_), do: nil

  defp maybe_merge(map, _key, nil), do: map
  defp maybe_merge(map, key, value), do: Map.put(map, key, value)
end
