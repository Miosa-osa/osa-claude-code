defmodule ClaudeCode.Skills.Loader do
  @moduledoc """
  Load skill definitions from the filesystem and parse their frontmatter.

  Ported from:
  - src/skills/loadSkillsDir.ts  (skill discovery, parsing, deduplication)
  - src/skills/mcpSkillBuilders.ts  (registers builder functions)

  ## Skill file layout

  Skills live in any of these three source trees, loaded in priority order:

  ```
  ~/.claude/skills/<skill-name>/SKILL.md     (user skills)
  .claude/skills/<skill-name>/SKILL.md       (project skills, per parent dir)
  <--add-dir>/.claude/skills/<skill-name>/SKILL.md
  ```

  Each skill is a directory whose only required file is `SKILL.md`.  Legacy
  single-file `.md` skills in a `/commands/` directory are also supported.

  ## Frontmatter fields

  ```yaml
  ---
  name: Display Name              # Optional human-readable name
  description: One-line summary   # Falls back to first markdown paragraph
  allowed-tools: [Read, Bash]     # Tool allowlist for this skill's subagent
  argument-hint: "<query>"        # Hint shown in autocomplete
  arguments: [ARG1, ARG2]         # Named argument placeholders
  when_to_use: "description"      # When the model should invoke this skill
  user-invocable: true            # Whether the user can type /skill-name
  disable-model-invocation: false # Skip the LLM call entirely (rare)
  context: fork                   # Run in a forked subagent
  agent: agent-name               # Named agent to dispatch to
  version: "1.0"                  # Optional version string
  model: claude-3-5-sonnet        # Override model for this skill
  effort: low|medium|high|int     # Effort tier for context budget
  ---
  ```

  ## Module init

  On first use this module registers the two builder callbacks in
  `ClaudeCode.Skills.McpBuilder` so that MCP skill discovery can call them
  without importing this module directly (cycle prevention).
  """

  require Logger

  alias ClaudeCode.Skills.McpBuilder

  # ── Types ─────────────────────────────────────────────────────────────────────

  @type loaded_from :: :skills | :commands_deprecated | :plugin | :managed | :bundled | :mcp

  @type source :: :user_settings | :project_settings | :policy_settings | :builtin

  @type skill :: %{
          name: String.t(),
          display_name: String.t() | nil,
          description: String.t(),
          has_user_specified_description: boolean(),
          allowed_tools: [String.t()],
          argument_hint: String.t() | nil,
          argument_names: [String.t()],
          when_to_use: String.t() | nil,
          version: String.t() | nil,
          model: String.t() | nil,
          disable_model_invocation: boolean(),
          user_invocable: boolean(),
          execution_context: :fork | nil,
          agent: String.t() | nil,
          effort: term(),
          base_dir: String.t() | nil,
          content: String.t(),
          content_length: non_neg_integer(),
          source: source(),
          loaded_from: loaded_from(),
          type: :prompt
        }

  # ── Module init — register MCP builder callbacks ──────────────────────────────

  # Register builder callbacks into McpBuilder when this module is first loaded.
  # The `on_load` callback fires when the BEAM loads the module chunk, which is
  # guaranteed to happen before any MCP server connects (they start after the
  # supervision tree, which loads all application modules).
  #
  # We use a try/rescue so that tests that do not start McpBuilder.GenServer
  # do not crash on module load.

  @after_compile __MODULE__

  def __after_compile__(_env, _bytecode) do
    # Deferred to runtime — McpBuilder GenServer isn't running during compilation.
    # Registration happens in Application.start or on first use instead.
    :ok
  end

  @doc false
  def register_builders do
    McpBuilder.register(%{
      create_skill: &__MODULE__.create_skill/1,
      parse_frontmatter_fields: &__MODULE__.parse_frontmatter_fields/3
    })
  catch
    :exit, _ -> :ok
  end

  # ── Public API — parsing ──────────────────────────────────────────────────────

  @doc """
  Parse all shared skill frontmatter fields from a parsed frontmatter map and
  the raw markdown content string.

  `resolved_name` is the skill's canonical name (derived from the directory
  name or file basename by the caller).  `description_fallback_label` is used
  when neither the frontmatter `description` field nor a leading paragraph is
  found; it defaults to `"Skill"`.

  Returns a map with every extracted field, suitable for passing directly to
  `create_skill/1`.
  """
  @spec parse_frontmatter_fields(
          frontmatter :: map(),
          markdown_content :: String.t(),
          resolved_name :: String.t(),
          description_fallback_label :: String.t()
        ) :: map()
  def parse_frontmatter_fields(
        frontmatter,
        markdown_content,
        resolved_name,
        description_fallback_label \\ "Skill"
      ) do
    validated_description = coerce_description(frontmatter["description"], resolved_name)

    description =
      validated_description ||
        extract_description_from_markdown(markdown_content, description_fallback_label)

    user_invocable =
      case frontmatter["user-invocable"] do
        nil -> true
        v -> parse_boolean(v)
      end

    model =
      case frontmatter["model"] do
        nil -> nil
        "inherit" -> nil
        v when is_binary(v) -> v
        _ -> nil
      end

    effort = parse_effort(frontmatter["effort"], resolved_name)

    %{
      display_name:
        if(frontmatter["name"] != nil, do: to_string(frontmatter["name"]), else: nil),
      description: description,
      has_user_specified_description: validated_description != nil,
      allowed_tools: parse_allowed_tools(frontmatter["allowed-tools"]),
      argument_hint:
        if(frontmatter["argument-hint"] != nil,
          do: to_string(frontmatter["argument-hint"]),
          else: nil
        ),
      argument_names: parse_argument_names(frontmatter["arguments"]),
      when_to_use: frontmatter["when_to_use"],
      version: if(frontmatter["version"] != nil, do: to_string(frontmatter["version"]), else: nil),
      model: model,
      disable_model_invocation: parse_boolean(frontmatter["disable-model-invocation"]),
      user_invocable: user_invocable,
      execution_context: if(frontmatter["context"] == "fork", do: :fork, else: nil),
      agent: frontmatter["agent"],
      effort: effort
    }
  end

  @doc """
  Create a skill map from the parsed fields plus the file-level metadata.

  The caller supplies the fields returned by `parse_frontmatter_fields/4` merged
  with:

  - `:skill_name`    — canonical name
  - `:markdown_content` — raw skill body
  - `:source`        — `:user_settings | :project_settings | :policy_settings | :builtin`
  - `:base_dir`      — absolute directory path where the skill lives (or `nil`)
  - `:loaded_from`   — atom from the `loaded_from` type

  Returns a skill map conforming to the `skill()` type.
  """
  @spec create_skill(map()) :: skill()
  def create_skill(params) do
    skill_name = Map.fetch!(params, :skill_name)
    markdown_content = Map.fetch!(params, :markdown_content)
    source = Map.fetch!(params, :source)
    base_dir = Map.get(params, :base_dir)
    loaded_from = Map.get(params, :loaded_from, :skills)

    %{
      type: :prompt,
      name: skill_name,
      display_name: params[:display_name],
      description: Map.get(params, :description, ""),
      has_user_specified_description: Map.get(params, :has_user_specified_description, false),
      allowed_tools: Map.get(params, :allowed_tools, []),
      argument_hint: params[:argument_hint],
      argument_names: Map.get(params, :argument_names, []),
      when_to_use: params[:when_to_use],
      version: params[:version],
      model: params[:model],
      disable_model_invocation: Map.get(params, :disable_model_invocation, false),
      user_invocable: Map.get(params, :user_invocable, true),
      execution_context: params[:execution_context],
      agent: params[:agent],
      effort: params[:effort],
      base_dir: base_dir,
      content: markdown_content,
      content_length: byte_size(markdown_content),
      source: source,
      loaded_from: loaded_from,
      is_hidden: !Map.get(params, :user_invocable, true)
    }
  end

  # ── Public API — discovery ────────────────────────────────────────────────────

  @doc """
  Load all user skills from `~/.claude/skills/`.

  Returns `{:ok, [skill()]}` or `{:error, reason}`.
  """
  @spec load_user_skills() :: {:ok, [skill()]} | {:error, term()}
  def load_user_skills do
    config_home =
      System.get_env("CLAUDE_CONFIG_DIR") || Path.join(System.user_home!(), ".claude")

    skills_dir = Path.join(config_home, "skills")
    load_skills_from_dir(skills_dir, :user_settings)
  end

  @doc """
  Load project skills from `.claude/skills/` relative to `project_root`.

  Returns `{:ok, [skill()]}` or `{:error, reason}`.
  """
  @spec load_project_skills(String.t()) :: {:ok, [skill()]} | {:error, term()}
  def load_project_skills(project_root) do
    skills_dir = Path.join([project_root, ".claude", "skills"])
    load_skills_from_dir(skills_dir, :project_settings)
  end

  @doc """
  Load all skills from the given directory.

  Expects the directory format: `<dir>/<skill-name>/SKILL.md`.

  Returns `{:ok, [skill()]}` or `{:error, :enoent}` when the directory does
  not exist.
  """
  @spec load_skills_from_dir(String.t(), source()) :: {:ok, [skill()]} | {:error, term()}
  def load_skills_from_dir(dir, source) do
    case File.ls(dir) do
      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        Logger.warning("[Skills.Loader] cannot list #{dir}: #{inspect(reason)}")
        {:ok, []}

      {:ok, entries} ->
        skills =
          entries
          |> Enum.map(fn entry ->
            skill_dir = Path.join(dir, entry)
            skill_file = Path.join(skill_dir, "SKILL.md")

            with true <- File.dir?(skill_dir),
                 {:ok, raw} <- File.read(skill_file) do
              {frontmatter, content} = parse_frontmatter(raw)
              parsed = parse_frontmatter_fields(frontmatter, content, entry)
              paths = parse_paths(frontmatter)

              skill =
                create_skill(
                  Map.merge(parsed, %{
                    skill_name: entry,
                    markdown_content: content,
                    source: source,
                    base_dir: skill_dir,
                    loaded_from: :skills,
                    paths: paths
                  })
                )

              {:ok, skill}
            else
              false ->
                nil

              {:error, :enoent} ->
                nil

              {:error, reason} ->
                Logger.warning(
                  "[Skills.Loader] failed to read #{skill_file}: #{inspect(reason)}"
                )

                nil
            end
          end)
          |> Enum.filter(fn
            {:ok, _} -> true
            _ -> false
          end)
          |> Enum.map(fn {:ok, skill} -> skill end)

        {:ok, skills}
    end
  end

  @doc """
  Deduplicate a list of skills by resolving their `base_dir` to a real path.

  Skills loaded from different paths that resolve to the same real path (e.g.,
  via symlinks or overlapping parent directories) are collapsed to the
  first-seen entry.  Order is preserved.
  """
  @spec deduplicate(skills :: [skill()]) :: [skill()]
  def deduplicate(skills) do
    {deduped, _seen} =
      Enum.reduce(skills, {[], MapSet.new()}, fn skill, {acc, seen} ->
        real =
          case skill[:base_dir] do
            nil -> nil
            dir -> file_real_path(dir)
          end

        if real != nil and MapSet.member?(seen, real) do
          Logger.debug("[Skills.Loader] skipping duplicate skill '#{skill.name}' (#{real})")
          {acc, seen}
        else
          seen2 = if real != nil, do: MapSet.put(seen, real), else: seen
          {[skill | acc], seen2}
        end
      end)

    Enum.reverse(deduped)
  end

  # ── Frontmatter parser ────────────────────────────────────────────────────────

  @doc """
  Split a raw skill file into `{frontmatter_map, markdown_body}`.

  The frontmatter block is delimited by leading and trailing `---` lines.
  Only string and boolean scalar values are parsed; lists use comma-split or
  YAML-style `[a, b]` syntax.

  Returns `{%{}, raw}` when no frontmatter delimiter is found.
  """
  @spec parse_frontmatter(String.t()) :: {map(), String.t()}
  def parse_frontmatter(raw) do
    case String.split(raw, ~r/\n?---\n/, parts: 3) do
      ["", yaml, rest] ->
        {parse_yaml_map(yaml), String.trim_leading(rest)}

      _ ->
        {%{}, raw}
    end
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  # Minimal YAML scalar/list parser for frontmatter.
  defp parse_yaml_map(yaml) do
    yaml
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [key, value] ->
          key = String.trim(key)
          value = String.trim(value)
          Map.put(acc, key, parse_yaml_value(value))

        _ ->
          acc
      end
    end)
  end

  defp parse_yaml_value("true"), do: true
  defp parse_yaml_value("false"), do: false
  defp parse_yaml_value("null"), do: nil
  defp parse_yaml_value("~"), do: nil

  defp parse_yaml_value("[" <> rest) do
    # Inline list: [a, b, c]
    inner = String.trim_trailing(rest, "]")

    inner
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_yaml_value(value), do: value

  defp coerce_description(nil, _name), do: nil
  defp coerce_description("", _name), do: nil

  defp coerce_description(v, _name) when is_binary(v), do: v

  defp coerce_description(v, name) do
    Logger.warning("[Skills.Loader] skill '#{name}' has non-string description: #{inspect(v)}")
    nil
  end

  defp extract_description_from_markdown(content, _label) do
    # Take the first non-empty, non-heading paragraph as the description.
    content
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> List.first("")
    |> String.trim()
  end

  defp parse_boolean(nil), do: false
  defp parse_boolean(true), do: true
  defp parse_boolean(false), do: false
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean("1"), do: true
  defp parse_boolean("0"), do: false
  defp parse_boolean(_), do: false

  defp parse_allowed_tools(nil), do: []
  defp parse_allowed_tools(""), do: []

  defp parse_allowed_tools(v) when is_list(v), do: Enum.map(v, &to_string/1)

  defp parse_allowed_tools(v) when is_binary(v) do
    v
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_allowed_tools(_), do: []

  defp parse_argument_names(nil), do: []
  defp parse_argument_names(""), do: []

  defp parse_argument_names(v) when is_list(v), do: Enum.map(v, &to_string/1)

  defp parse_argument_names(v) when is_binary(v) do
    v
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_argument_names(_), do: []

  @effort_levels ["low", "medium", "high"]

  defp parse_effort(nil, _name), do: nil

  defp parse_effort(v, _name) when is_binary(v) and v in @effort_levels, do: v

  defp parse_effort(v, name) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} ->
        n

      _ ->
        Logger.warning(
          "[Skills.Loader] skill '#{name}' has invalid effort '#{v}'. " <>
            "Valid options: #{Enum.join(@effort_levels, ", ")} or an integer"
        )

        nil
    end
  end

  defp parse_effort(v, _name) when is_integer(v), do: v

  defp parse_effort(v, name) do
    Logger.warning("[Skills.Loader] skill '#{name}' has unparseable effort: #{inspect(v)}")
    nil
  end

  # Parse the `paths` frontmatter key into a list of glob patterns.
  # Returns nil when no paths are specified or all patterns are match-all.
  defp parse_paths(frontmatter) do
    case frontmatter["paths"] do
      nil ->
        nil

      v ->
        patterns =
          v
          |> parse_allowed_tools()
          |> Enum.map(fn p ->
            # Remove /** suffix — ignore library treats 'path' as matching
            # both the path itself and everything inside it.
            if String.ends_with?(p, "/**"), do: String.slice(p, 0..-4//1), else: p
          end)
          |> Enum.reject(&(&1 == ""))

        if patterns == [] or Enum.all?(patterns, &(&1 == "**")) do
          nil
        else
          patterns
        end
    end
  end

  defp file_real_path(path) do
    case File.real_path(path) do
      {:ok, real} -> real
      {:error, _} -> nil
    end
  end
end
