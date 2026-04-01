defmodule ClaudeCode.Utils.Plugins.ValidatePlugin do
  @moduledoc """
  Plugin and marketplace manifest validation utilities.

  Mirrors `plugins/validatePlugin.ts`.

  Provides developer-facing validation (used by `claude plugin validate` and
  the CLI) that is stricter than the runtime loader — it surfaces typos,
  missing fields, and structural issues that the load path silently strips.

  Runtime loading uses `Schemas.validate_plugin_manifest/1` which is lenient;
  this module applies the same checks plus extra developer warnings.
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.Schemas

  # Fields that belong in marketplace.json entries but not plugin.json.
  # Surfaced as warnings (not errors) because the runtime loader strips them
  # silently — they're harmless but confusing for plugin authors.
  @marketplace_only_manifest_fields MapSet.new(~w[category source tags strict id])

  # ---------------------------------------------------------------------------
  # Result types
  # ---------------------------------------------------------------------------

  @type file_type :: :plugin | :marketplace | :skill | :agent | :command | :hooks

  @type validation_error :: %{path: String.t(), message: String.t(), code: String.t() | nil}
  @type validation_warning :: %{path: String.t(), message: String.t()}

  @type validation_result :: %{
    success: boolean(),
    errors: [validation_error()],
    warnings: [validation_warning()],
    file_path: String.t(),
    file_type: file_type()
  }

  # ---------------------------------------------------------------------------
  # Plugin manifest validation
  # ---------------------------------------------------------------------------

  @doc """
  Validate a plugin manifest file (`plugin.json`).

  Returns a `t:validation_result/0` map with `success: true` when there are no errors.
  Warnings are always accumulated regardless of success.
  """
  @spec validate_plugin_manifest(String.t()) :: validation_result()
  def validate_plugin_manifest(file_path) when is_binary(file_path) do
    absolute_path = Path.expand(file_path)

    case File.read(absolute_path) do
      {:error, :enoent} ->
        result(false, [file_error("ENOENT", "File not found: #{absolute_path}")], [], absolute_path, :plugin)

      {:error, :eisdir} ->
        result(false, [file_error("EISDIR", "Path is not a file: #{absolute_path}")], [], absolute_path, :plugin)

      {:error, reason} ->
        result(false, [file_error(nil, "Failed to read file: #{inspect(reason)}")], [], absolute_path, :plugin)

      {:ok, content} ->
        validate_plugin_content(content, absolute_path)
    end
  end

  defp validate_plugin_content(content, absolute_path) do
    case Jason.decode(content) do
      {:error, reason} ->
        result(false,
          [%{path: "json", message: "Invalid JSON syntax: #{inspect(reason)}", code: nil}],
          [], absolute_path, :plugin)

      {:ok, parsed} when is_map(parsed) ->
        errors = check_path_traversal_plugin(parsed)
        {parsed_stripped, warnings} = strip_marketplace_only_fields(parsed)

        # Schema-validate the stripped map
        schema_errors =
          case Schemas.validate_plugin_manifest(parsed_stripped) do
            {:ok, _} -> []
            {:error, msgs} -> Enum.map(msgs, &%{path: "root", message: &1, code: nil})
          end

        all_errors = errors ++ schema_errors
        extra_warnings = if all_errors == [], do: plugin_manifest_warnings(parsed_stripped), else: []

        result(
          all_errors == [],
          all_errors,
          warnings ++ extra_warnings,
          absolute_path,
          :plugin
        )

      {:ok, _} ->
        result(false,
          [%{path: "root", message: "Plugin manifest must be a JSON object", code: nil}],
          [], absolute_path, :plugin)
    end
  end

  # Check for path traversal in commands, agents, skills arrays
  defp check_path_traversal_plugin(%{"commands" => cmds} = obj) do
    c_errors = check_path_traversal_list(cmds, "commands")
    a_errors = check_path_traversal_list(Map.get(obj, "agents", []), "agents")
    s_errors = check_path_traversal_list(Map.get(obj, "skills", []), "skills")
    c_errors ++ a_errors ++ s_errors
  end

  defp check_path_traversal_plugin(obj) do
    a_errors = check_path_traversal_list(Map.get(obj, "agents", []), "agents")
    s_errors = check_path_traversal_list(Map.get(obj, "skills", []), "skills")
    a_errors ++ s_errors
  end

  defp check_path_traversal_list(items, field) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, i} ->
      if is_binary(item) and String.contains?(item, "..") do
        [%{
          path: "#{field}[#{i}]",
          message: "Path contains \"..\" which could be a path traversal attempt: #{item}",
          code: nil
        }]
      else
        []
      end
    end)
  end

  defp check_path_traversal_list(_, _), do: []

  defp strip_marketplace_only_fields(obj) when is_map(obj) do
    stray_keys = Map.keys(obj) |> Enum.filter(&MapSet.member?(@marketplace_only_manifest_fields, &1))

    if stray_keys == [] do
      {obj, []}
    else
      stripped = Map.drop(obj, stray_keys)
      warnings =
        Enum.map(stray_keys, fn key ->
          %{
            path: key,
            message:
              "Field '#{key}' belongs in the marketplace entry (marketplace.json), " <>
                "not plugin.json. It's harmless here but unused — Claude Code " <>
                "ignores it at load time."
          }
        end)

      {stripped, warnings}
    end
  end

  defp plugin_manifest_warnings(data) do
    name = Map.get(data, "name") || Map.get(data, :name, "")
    warnings = []

    # Warn if name is not strict kebab-case
    warnings =
      if name != "" and not Regex.match?(~r/^[a-z0-9]+(-[a-z0-9]+)*$/, name) do
        [%{
          path: "name",
          message:
            "Plugin name \"#{name}\" is not kebab-case. Claude Code accepts " <>
              "it, but the Claude.ai marketplace sync requires kebab-case " <>
              "(lowercase letters, digits, and hyphens only, e.g., \"my-plugin\")."
        } | warnings]
      else
        warnings
      end

    # Warn if no version
    warnings =
      case Map.get(data, "version") do
        nil ->
          [%{
            path: "version",
            message: "No version specified. Consider adding a version following semver (e.g., \"1.0.0\")"
          } | warnings]
        _ -> warnings
      end

    # Warn if no description
    warnings =
      case Map.get(data, "description") do
        nil ->
          [%{
            path: "description",
            message: "No description provided. Adding a description helps users understand what your plugin does"
          } | warnings]
        _ -> warnings
      end

    # Warn if no author
    warnings =
      case Map.get(data, "author") do
        nil ->
          [%{
            path: "author",
            message: "No author information provided. Consider adding author details for plugin attribution"
          } | warnings]
        _ -> warnings
      end

    Enum.reverse(warnings)
  end

  # ---------------------------------------------------------------------------
  # Marketplace manifest validation
  # ---------------------------------------------------------------------------

  @doc """
  Validate a marketplace manifest file (`marketplace.json`).
  """
  @spec validate_marketplace_manifest(String.t()) :: validation_result()
  def validate_marketplace_manifest(file_path) when is_binary(file_path) do
    absolute_path = Path.expand(file_path)

    case File.read(absolute_path) do
      {:error, :enoent} ->
        result(false, [file_error("ENOENT", "File not found: #{absolute_path}")], [], absolute_path, :marketplace)

      {:error, :eisdir} ->
        result(false, [file_error("EISDIR", "Path is not a file: #{absolute_path}")], [], absolute_path, :marketplace)

      {:error, reason} ->
        result(false, [file_error(nil, "Failed to read file: #{inspect(reason)}")], [], absolute_path, :marketplace)

      {:ok, content} ->
        validate_marketplace_content(content, absolute_path)
    end
  end

  defp validate_marketplace_content(content, absolute_path) do
    case Jason.decode(content) do
      {:error, reason} ->
        result(false,
          [%{path: "json", message: "Invalid JSON syntax: #{inspect(reason)}", code: nil}],
          [], absolute_path, :marketplace)

      {:ok, parsed} when is_map(parsed) ->
        traversal_errors = check_path_traversal_marketplace(parsed)

        schema_errors =
          case Schemas.validate_marketplace_manifest(parsed) do
            {:ok, _} -> []
            {:error, msgs} -> Enum.map(msgs, &%{path: "root", message: &1, code: nil})
          end

        all_errors = traversal_errors ++ schema_errors

        extra_warnings =
          if all_errors == [] do
            marketplace_manifest_warnings(parsed, absolute_path)
          else
            []
          end

        result(all_errors == [], all_errors, extra_warnings, absolute_path, :marketplace)

      {:ok, _} ->
        result(false,
          [%{path: "root", message: "Marketplace manifest must be a JSON object", code: nil}],
          [], absolute_path, :marketplace)
    end
  end

  defp check_path_traversal_marketplace(%{"plugins" => plugins}) when is_list(plugins) do
    plugins
    |> Enum.with_index()
    |> Enum.flat_map(fn {plugin, i} ->
      if is_map(plugin) do
        case Map.get(plugin, "source") do
          source when is_binary(source) ->
            if String.contains?(source, "..") do
              hint = marketplace_source_hint(source)
              [%{path: "plugins[#{i}].source", message: "Path contains \"..\": #{source}. #{hint}", code: nil}]
            else
              []
            end

          source when is_map(source) ->
            case Map.get(source, "path") do
              path when is_binary(path) ->
                if String.contains?(path, "..") do
                  [%{
                    path: "plugins[#{i}].source.path",
                    message: "Path contains \"..\" which could be a path traversal attempt: #{path}",
                    code: nil
                  }]
                else
                  []
                end

              _ -> []
            end

          _ -> []
        end
      else
        []
      end
    end)
  end

  defp check_path_traversal_marketplace(_), do: []

  defp marketplace_source_hint(p) do
    stripped = Regex.replace(~r/^(\.\.\/)+/, p, "")
    corrected = if stripped != p, do: "./#{stripped}", else: "./plugins/my-plugin"

    "Plugin source paths are resolved relative to the marketplace root (the directory " <>
      "containing .claude-plugin/), not relative to marketplace.json. " <>
      "Use \"#{corrected}\" instead of \"#{p}\"."
  end

  defp marketplace_manifest_warnings(data, absolute_path) do
    plugins = Map.get(data, "plugins", [])
    warnings = []

    # Warn if no plugins
    warnings =
      if is_list(plugins) and plugins == [] do
        [%{path: "plugins", message: "Marketplace has no plugins defined"} | warnings]
      else
        warnings
      end

    # Check for duplicate names
    dup_errors =
      if is_list(plugins) do
        plugins
        |> Enum.with_index()
        |> Enum.flat_map(fn {plugin, i} ->
          name = if is_map(plugin), do: Map.get(plugin, "name"), else: nil
          if name do
            count = Enum.count(plugins, fn p -> is_map(p) and Map.get(p, "name") == name end)
            if count > 1 do
              [%{path: "plugins[#{i}].name", message: "Duplicate plugin name \"#{name}\" found in marketplace"}]
            else
              []
            end
          else
            []
          end
        end)
      else
        []
      end

    # Version mismatch check for local sources
    version_warnings = check_local_plugin_version_mismatches(plugins, absolute_path)

    # Warn if no metadata description
    desc_warnings =
      case get_in(data, ["metadata", "description"]) do
        nil ->
          [%{
            path: "metadata.description",
            message: "No marketplace description provided. Adding a description helps users understand what this marketplace offers"
          }]
        _ -> []
      end

    dup_errors ++ version_warnings ++ desc_warnings ++ Enum.reverse(warnings)
  end

  defp check_local_plugin_version_mismatches(plugins, marketplace_path) when is_list(plugins) do
    manifest_dir = Path.dirname(marketplace_path)
    marketplace_root =
      if Path.basename(manifest_dir) == ".claude-plugin",
        do: Path.dirname(manifest_dir),
        else: manifest_dir

    plugins
    |> Enum.with_index()
    |> Enum.flat_map(fn {entry, i} ->
      if is_map(entry) do
        entry_version = Map.get(entry, "version")
        source = Map.get(entry, "source")

        if entry_version && is_binary(source) && String.starts_with?(source, "./") do
          plugin_json_path = Path.join([marketplace_root, source, ".claude-plugin", "plugin.json"])

          case File.read(plugin_json_path) do
            {:ok, content} ->
              case Jason.decode(content) do
                {:ok, %{"version" => manifest_version}} when is_binary(manifest_version) ->
                  if manifest_version != entry_version do
                    [%{
                      path: "plugins[#{i}].version",
                      message:
                        "Entry declares version \"#{entry_version}\" but #{source}/.claude-plugin/plugin.json says \"#{manifest_version}\". " <>
                          "At install time, plugin.json wins (calculatePluginVersion precedence) — the entry version is silently ignored. " <>
                          "Update this entry to \"#{manifest_version}\" to match."
                    }]
                  else
                    []
                  end

                _ -> []
              end

            _ -> []
          end
        else
          []
        end
      else
        []
      end
    end)
  end

  defp check_local_plugin_version_mismatches(_, _), do: []

  # ---------------------------------------------------------------------------
  # Component file validation (skills, agents, commands)
  # ---------------------------------------------------------------------------

  @doc """
  Validate the YAML frontmatter in a plugin component markdown file.

  Returns a `t:validation_result/0`. The runtime loader silently drops
  unparseable frontmatter; this surfaces what would be dropped.
  """
  @spec validate_component_file(String.t(), String.t(), :skill | :agent | :command) ::
          validation_result()
  def validate_component_file(file_path, content, file_type)
      when file_type in [:skill, :agent, :command] do
    errors = []
    warnings = []

    frontmatter_regex = ~r/^---\n(.*?)\n---/s

    case Regex.run(frontmatter_regex, content, capture: :all_but_first) do
      nil ->
        warnings = [%{
          path: "frontmatter",
          message:
            "No frontmatter block found. Add YAML frontmatter between --- delimiters " <>
              "at the top of the file to set description and other metadata."
        } | warnings]

        result(true, errors, warnings, file_path, file_type)

      [frontmatter_text] ->
        case YamlElixir.read_from_string(frontmatter_text) do
          {:error, reason} ->
            errors = [%{
              path: "frontmatter",
              message:
                "YAML frontmatter failed to parse: #{inspect(reason)}. " <>
                  "At runtime this #{file_type} loads with empty metadata (all frontmatter " <>
                  "fields silently dropped).",
              code: nil
            } | errors]

            result(false, errors, warnings, file_path, file_type)

          {:ok, parsed} when not is_map(parsed) ->
            type_desc =
              cond do
                is_list(parsed) -> "an array"
                is_nil(parsed) -> "null"
                true -> inspect(parsed)
              end

            errors = [%{
              path: "frontmatter",
              message: "Frontmatter must be a YAML mapping (key: value pairs), got #{type_desc}.",
              code: nil
            } | errors]

            result(false, errors, warnings, file_path, file_type)

          {:ok, fm} when is_map(fm) ->
            {errors, warnings} = validate_frontmatter_fields(fm, errors, warnings, file_type)
            result(errors == [], errors, warnings, file_path, file_type)
        end
    end
  end

  defp validate_frontmatter_fields(fm, errors, warnings, file_type) do
    {errors, warnings} =
      case Map.get(fm, "description") do
        nil ->
          w = %{
            path: "description",
            message:
              "No description in frontmatter. A description helps users and Claude " <>
                "understand when to use this #{file_type}."
          }
          {errors, [w | warnings]}

        d when is_map(d) or is_list(d) ->
          e = %{
            path: "description",
            message:
              "description must be a string, got #{if is_list(d), do: "array", else: "map"}. " <>
                "At runtime this value is dropped.",
            code: nil
          }
          {[e | errors], warnings}

        _ ->
          {errors, warnings}
      end

    # name: must be a string if present
    {errors, warnings} =
      case Map.get(fm, "name") do
        nil -> {errors, warnings}
        name when not is_binary(name) ->
          e = %{path: "name", message: "name must be a string, got #{typeof(name)}.", code: nil}
          {[e | errors], warnings}
        _ -> {errors, warnings}
      end

    # allowed-tools: string or array of strings
    {errors, warnings} =
      case Map.get(fm, "allowed-tools") do
        nil -> {errors, warnings}
        at when not is_binary(at) and not is_list(at) ->
          e = %{
            path: "allowed-tools",
            message: "allowed-tools must be a string or array of strings, got #{typeof(at)}.",
            code: nil
          }
          {[e | errors], warnings}
        at when is_list(at) ->
          if Enum.any?(at, &(not is_binary(&1))) do
            e = %{
              path: "allowed-tools",
              message: "allowed-tools array must contain only strings.",
              code: nil
            }
            {[e | errors], warnings}
          else
            {errors, warnings}
          end
        _ -> {errors, warnings}
      end

    # shell: 'bash' | 'powershell'
    {errors, warnings} =
      case Map.get(fm, "shell") do
        nil -> {errors, warnings}
        sh when not is_binary(sh) ->
          e = %{path: "shell", message: "shell must be a string, got #{typeof(sh)}.", code: nil}
          {[e | errors], warnings}
        sh ->
          normalized = sh |> String.trim() |> String.downcase()
          if normalized not in ["bash", "powershell"] do
            e = %{path: "shell", message: "shell must be 'bash' or 'powershell', got '#{sh}'.", code: nil}
            {[e | errors], warnings}
          else
            {errors, warnings}
          end
      end

    {errors, warnings}
  end

  # ---------------------------------------------------------------------------
  # hooks.json validation
  # ---------------------------------------------------------------------------

  @doc """
  Validate a plugin's `hooks.json` file.

  Unlike frontmatter, a bad hooks.json breaks the entire plugin at runtime
  (the loader uses strict parse, not safe parse). Missing file is OK
  (hooks are optional).
  """
  @spec validate_hooks_json(String.t()) :: validation_result()
  def validate_hooks_json(file_path) when is_binary(file_path) do
    case File.read(file_path) do
      {:error, :enoent} ->
        result(true, [], [], file_path, :hooks)

      {:error, reason} ->
        result(false,
          [file_error(nil, "Failed to read file: #{inspect(reason)}")],
          [], file_path, :hooks)

      {:ok, content} ->
        case Jason.decode(content) do
          {:error, reason} ->
            result(false, [%{
              path: "json",
              message:
                "Invalid JSON syntax: #{inspect(reason)}. " <>
                  "At runtime this breaks the entire plugin load.",
              code: nil
            }], [], file_path, :hooks)

          {:ok, parsed} ->
            # Validate against the plugin hooks schema
            case validate_hooks_schema(parsed) do
              :ok ->
                result(true, [], [], file_path, :hooks)

              {:error, msgs} ->
                errors = Enum.map(msgs, &%{path: "root", message: &1, code: nil})
                result(false, errors, [], file_path, :hooks)
            end
        end
    end
  end

  # Minimal hooks schema validation (checks top-level structure)
  defp validate_hooks_schema(data) when is_map(data) do
    # hooks key must be present and be a map if present
    case Map.get(data, "hooks") do
      nil ->
        {:error, ["hooks.json must have a 'hooks' key"]}

      hooks when is_map(hooks) ->
        :ok

      _ ->
        {:error, ["'hooks' must be an object (map of event → matchers)"]}
    end
  end

  defp validate_hooks_schema(_), do: {:error, ["hooks.json must be a JSON object"]}

  # ---------------------------------------------------------------------------
  # Plugin contents validation (skills, agents, commands, hooks)
  # ---------------------------------------------------------------------------

  @doc """
  Validate the content files inside a plugin directory — skills, agents,
  commands, and hooks.json.

  Returns one `t:validation_result/0` per file that has errors or warnings.
  A clean plugin returns an empty list.
  """
  @spec validate_plugin_contents(String.t()) :: [validation_result()]
  def validate_plugin_contents(plugin_dir) when is_binary(plugin_dir) do
    component_dirs = [
      {:skill, Path.join(plugin_dir, "skills")},
      {:agent, Path.join(plugin_dir, "agents")},
      {:command, Path.join(plugin_dir, "commands")}
    ]

    component_results =
      Enum.flat_map(component_dirs, fn {file_type, dir} ->
        files = collect_markdown(dir, file_type == :skill)

        Enum.flat_map(files, fn file_path ->
          case File.read(file_path) do
            {:error, :enoent} ->
              # Expected for speculative skill paths (subdirs without SKILL.md)
              []

            {:error, reason} ->
              [result(false,
                [%{path: "file", message: "Failed to read: #{inspect(reason)}", code: nil}],
                [], file_path, file_type)]

            {:ok, content} ->
              r = validate_component_file(file_path, content, file_type)
              if r.errors != [] or r.warnings != [], do: [r], else: []
          end
        end)
      end)

    hooks_path = Path.join([plugin_dir, "hooks", "hooks.json"])
    hooks_result = validate_hooks_json(hooks_path)

    hook_results =
      if hooks_result.errors != [] or hooks_result.warnings != [],
        do: [hooks_result],
        else: []

    component_results ++ hook_results
  end

  # ---------------------------------------------------------------------------
  # Auto-detect manifest type and validate
  # ---------------------------------------------------------------------------

  @doc """
  Validate a manifest file or directory (auto-detects type).
  """
  @spec validate_manifest(String.t()) :: validation_result()
  def validate_manifest(file_path) when is_binary(file_path) do
    absolute_path = Path.expand(file_path)

    cond do
      File.dir?(absolute_path) ->
        validate_manifest_directory(absolute_path)

      true ->
        case detect_manifest_type(absolute_path) do
          :plugin -> validate_plugin_manifest(absolute_path)
          :marketplace -> validate_marketplace_manifest(absolute_path)
          :unknown -> validate_manifest_unknown(absolute_path)
        end
    end
  end

  defp validate_manifest_directory(absolute_path) do
    marketplace_path = Path.join([absolute_path, ".claude-plugin", "marketplace.json"])
    marketplace_result = validate_marketplace_manifest(marketplace_path)

    # Only fall through if the file was not found (ENOENT)
    if hd(marketplace_result.errors || [nil]) |> error_code() == "ENOENT" do
      plugin_path = Path.join([absolute_path, ".claude-plugin", "plugin.json"])
      plugin_result = validate_plugin_manifest(plugin_path)

      if hd(plugin_result.errors || [nil]) |> error_code() == "ENOENT" do
        result(false, [%{
          path: "directory",
          message: "No manifest found in directory. Expected .claude-plugin/marketplace.json or .claude-plugin/plugin.json",
          code: nil
        }], [], absolute_path, :plugin)
      else
        plugin_result
      end
    else
      marketplace_result
    end
  end

  defp validate_manifest_unknown(absolute_path) do
    case File.read(absolute_path) do
      {:error, :enoent} ->
        result(false,
          [file_error("ENOENT", "File not found: #{absolute_path}")],
          [], absolute_path, :plugin)

      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"plugins" => plugins}} when is_list(plugins) ->
            validate_marketplace_manifest(absolute_path)

          _ ->
            validate_plugin_manifest(absolute_path)
        end

      _ ->
        validate_plugin_manifest(absolute_path)
    end
  end

  defp detect_manifest_type(file_path) do
    basename = Path.basename(file_path)
    dirname = file_path |> Path.dirname() |> Path.basename()

    cond do
      basename == "plugin.json" -> :plugin
      basename == "marketplace.json" -> :marketplace
      dirname == ".claude-plugin" -> :plugin
      true -> :unknown
    end
  end

  # ---------------------------------------------------------------------------
  # Markdown collection helpers
  # ---------------------------------------------------------------------------

  defp collect_markdown(dir, is_skills_dir) do
    case File.ls(dir) do
      {:error, _} ->
        []

      {:ok, entries} ->
        if is_skills_dir do
          # Skills: only SKILL.md inside each subdirectory
          entries
          |> Enum.filter(fn name -> File.dir?(Path.join(dir, name)) end)
          |> Enum.map(fn name -> Path.join([dir, name, "SKILL.md"]) end)
        else
          # Commands/agents: recurse and collect all .md files
          Enum.flat_map(entries, fn name ->
            full = Path.join(dir, name)

            cond do
              File.dir?(full) -> collect_markdown(full, false)
              File.regular?(full) and String.ends_with?(String.downcase(name), ".md") -> [full]
              true -> []
            end
          end)
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp result(success, errors, warnings, file_path, file_type) do
    %{
      success: success,
      errors: errors,
      warnings: warnings,
      file_path: file_path,
      file_type: file_type
    }
  end

  defp file_error(code, message) do
    %{path: "file", message: message, code: code}
  end

  defp error_code(nil), do: nil
  defp error_code(%{code: code}), do: code
  defp error_code(_), do: nil

  defp typeof(v) do
    cond do
      is_binary(v) -> "string"
      is_integer(v) -> "integer"
      is_float(v) -> "float"
      is_boolean(v) -> "boolean"
      is_list(v) -> "array"
      is_map(v) -> "map"
      is_nil(v) -> "null"
      is_atom(v) -> "atom"
      true -> "unknown"
    end
  end
end
