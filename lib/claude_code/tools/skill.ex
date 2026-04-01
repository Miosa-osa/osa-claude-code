defmodule ClaudeCode.Tools.Skill do
  @moduledoc """
  Execute a named skill from the skill registry.

  Ported from the skill-execution path in:
  - src/skills/loadSkillsDir.ts  (getPromptForCommand)
  - src/skills/bundledSkills.ts  (getBundledSkillDefinition)

  ## How it works

  The `Skill` tool is the mechanism by which slash-commands and model-invoked
  skills are dispatched at runtime.  When the user or model invokes `/verify`
  or a skill the model selects, the runtime calls this tool with the skill name
  and optional argument string.

  Execution steps:

  1. Resolve the skill by name from `ClaudeCode.Skills.Registry`.
  2. Substitute `$ARG` / `$1` / `{{arg}}` placeholders with the caller-supplied
     argument string.
  3. Prepend the skill's `base_dir` context line when a directory is set
     (so that `${CLAUDE_SKILL_DIR}` substitutions in the prompt work correctly).
  4. Replace `${CLAUDE_SESSION_ID}` with the current session ID from context.
  5. Return the expanded prompt as the tool result — the query loop injects it
     as a user message so the next model turn executes the skill.

  ## Tool permissions

  Skills inherit the permission level of the session they are invoked in.
  The `allowed_tools` field on the skill definition is advisory: it is passed
  back in the result so the caller can constrain the tool set for any
  subagent spawned to execute the skill.

  ## Differences from the TypeScript source

  - Shell command execution (`!`` cmd ```) in skill prompts is NOT performed
    here; it is delegated to the caller (session) if required.
  - MCP skills (loaded_from: :mcp) skip shell execution in the source too;
    this implementation is consistent with that constraint.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Skills.Registry

  # ── Behaviour callbacks ───────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Skill"

  @impl ClaudeCode.Tool
  def description do
    "Execute a named skill from the skill registry. " <>
      "Provide the skill name and an optional argument string. " <>
      "Skills are reusable prompt templates that guide specific workflows."
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "name" => %{
          "type" => "string",
          "description" => "The canonical skill name (e.g., \"verify\", \"debug\", \"remember\")."
        },
        "argument" => %{
          "type" => "string",
          "description" =>
            "Optional argument string passed to the skill. " <>
              "Replaces $ARG, $1, and {{arg}} placeholders in the skill prompt."
        }
      },
      "required" => ["name"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"name" => name}, _context) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed == "" do
      {:error, "skill name must not be empty", 1}
    else
      :ok
    end
  end

  def validate_input(_params, _context), do: {:error, "\"name\" is required", 1}

  @impl ClaudeCode.Tool
  def check_permissions(%{"name" => name}, context) do
    project_root = Map.get(context, :project_root)
    mode = context |> Map.get(:tool_permission_context, %{}) |> Map.get(:mode, :default)

    if mode == :plan do
      :deny
    else
      case Registry.get_by_name(name, project_root) do
        {:ok, _skill} -> :allow
        {:error, :not_found} -> {:ask, "Skill \"#{name}\" is not registered."}
      end
    end
  end

  @impl ClaudeCode.Tool
  def execute(%{"name" => name} = params, context) do
    argument = Map.get(params, "argument", "")
    project_root = Map.get(context, :project_root)
    session_id = Map.get(context, :session_id, "")

    case Registry.get_by_name(name, project_root) do
      {:error, :not_found} ->
        {:error, "Skill \"#{name}\" not found. Use ListSkills to see available skills."}

      {:ok, skill} ->
        prompt = expand_skill_prompt(skill, argument, session_id)

        result =
          ClaudeCode.Tool.ok_result(prompt,
            metadata: %{
              skill_name: skill.name,
              allowed_tools: Map.get(skill, :allowed_tools, []),
              execution_context: Map.get(skill, :execution_context),
              agent: Map.get(skill, :agent),
              disable_model_invocation: Map.get(skill, :disable_model_invocation, false)
            }
          )

        {:ok, result}
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def destructive?(_params), do: false

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "execute skills, run skill templates, invoke slash commands"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"name" => name}), do: name
  def to_auto_classifier_input(_), do: ""

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp expand_skill_prompt(skill, argument, session_id) do
    content = Map.get(skill, :content, "")
    base_dir = Map.get(skill, :base_dir)

    # Prepend base_dir context line so ${CLAUDE_SKILL_DIR} references work.
    content =
      if base_dir && base_dir != "" do
        "Base directory for this skill: #{base_dir}\n\n#{content}"
      else
        content
      end

    # Substitute argument placeholders.
    content = substitute_argument(content, argument, skill)

    # Replace ${CLAUDE_SKILL_DIR}.
    content =
      if base_dir && base_dir != "" do
        String.replace(content, "${CLAUDE_SKILL_DIR}", base_dir)
      else
        content
      end

    # Replace ${CLAUDE_SESSION_ID}.
    String.replace(content, "${CLAUDE_SESSION_ID}", session_id)
  end

  # Substitute argument into the prompt for the skill.
  # Supports $ARG, $1, and {{arg}} placeholder styles, as well as named
  # argument placeholders built from the skill's argument_names list.
  defp substitute_argument(content, argument, skill) when is_binary(argument) and argument != "" do
    argument_names = Map.get(skill, :argument_names, [])

    content
    |> String.replace("$ARG", argument)
    |> String.replace("$1", argument)
    |> String.replace("{{arg}}", argument)
    |> substitute_named_args(argument, argument_names)
  end

  defp substitute_argument(content, _argument, _skill), do: content

  defp substitute_named_args(content, argument, [first | _rest]) do
    # When there are named arguments, $1 maps to the first, etc.
    # For a single-argument invocation we substitute only the first name.
    String.replace(content, "$#{first}", argument)
  end

  defp substitute_named_args(content, _argument, []), do: content
end
