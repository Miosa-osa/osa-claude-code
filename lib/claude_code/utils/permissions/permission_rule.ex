defmodule ClaudeCode.Utils.Permissions.PermissionRule do
  @moduledoc """
  Permission rule types and schemas.

  Ported from: src/utils/permissions/PermissionRule.ts

  A permission rule associates a tool with a behaviour (allow / deny / ask) and
  an optional content string that tools may interpret in a tool-specific way
  (e.g., a Bash prefix pattern, a file-path glob, etc.).

  ## Behaviours

  - `:allow` — the rule auto-allows the tool to run.
  - `:deny`  — the rule prevents the tool from running.
  - `:ask`   — the rule forces a confirmation prompt.

  ## Sources

  Rules are loaded from multiple configuration layers (user settings, project
  settings, local settings, policy/managed settings, CLI arguments, session
  state, and slash-command frontmatter).
  """

  @type permission_behavior :: :allow | :deny | :ask

  @type permission_rule_source ::
          :user_settings
          | :project_settings
          | :local_settings
          | :policy_settings
          | :flag_settings
          | :cli_arg
          | :command
          | :session

  @type permission_rule_value :: %{
          tool_name: String.t(),
          rule_content: String.t() | nil
        }

  @type permission_rule :: %{
          source: permission_rule_source(),
          rule_behavior: permission_behavior(),
          rule_value: permission_rule_value()
        }

  @permission_behaviors [:allow, :deny, :ask]

  @doc "Returns all valid permission behaviours."
  @spec permission_behaviors() :: [permission_behavior()]
  def permission_behaviors, do: @permission_behaviors

  @doc "Validates whether a term is a recognised permission behaviour."
  @spec valid_behavior?(term()) :: boolean()
  def valid_behavior?(b), do: b in @permission_behaviors

  @doc "Builds a `permission_rule_value` map."
  @spec new_rule_value(String.t(), String.t() | nil) :: permission_rule_value()
  def new_rule_value(tool_name, rule_content \\ nil) do
    %{tool_name: tool_name, rule_content: rule_content}
  end

  @doc "Builds a `permission_rule` map."
  @spec new_rule(permission_rule_source(), permission_behavior(), permission_rule_value()) ::
          permission_rule()
  def new_rule(source, behavior, rule_value) do
    %{source: source, rule_behavior: behavior, rule_value: rule_value}
  end
end
