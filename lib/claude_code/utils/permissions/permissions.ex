defmodule ClaudeCode.Utils.Permissions.Permissions do
  @moduledoc """
  Core permission evaluation engine.

  Ported from: src/utils/permissions/permissions.ts

  This module implements the main `can_use_tool?/3` flow:

  1. Check deny rules — if any match, deny immediately.
  2. Check bypass-permissions / plan / dontAsk modes.
  3. Check always-allow rules — if any match, allow.
  4. Check always-ask rules — if any match, prompt the user.
  5. Fall back to mode-specific default (prompt for default/plan, auto-allow
     for acceptEdits in CWD, bypass for bypassPermissions).

  It also provides helpers for:
  - Extracting typed rule lists from a context
  - Building human-readable permission-request messages
  - Applying permission-rule sets to a context (from settings)

  ## Permission rule sources

  Rules are loaded from all enabled settings sources plus session/CLI sources,
  in a fixed precedence order defined by `@permission_rule_sources`.
  """

  require Logger

  alias ClaudeCode.Utils.Permissions.PermissionRuleParser

  @permission_rule_sources [
    :policy_settings,
    :flag_settings,
    :user_settings,
    :project_settings,
    :local_settings,
    :cli_arg,
    :command,
    :session
  ]

  # ── Source display strings ─────────────────────────────────────────────────

  @source_display_strings %{
    policy_settings: "managed settings",
    flag_settings: "flag settings",
    user_settings: "user settings",
    project_settings: "project settings",
    local_settings: "local settings",
    cli_arg: "command-line argument",
    command: "slash command",
    session: "session"
  }

  @doc "Returns the human-readable display name for a permission rule source."
  @spec permission_rule_source_display_string(atom()) :: String.t()
  def permission_rule_source_display_string(source) do
    Map.get(@source_display_strings, source, Atom.to_string(source))
  end

  # ── Rule accessors ────────────────────────────────────────────────────────

  @doc "Returns all allow rules from the context as typed `PermissionRule` maps."
  @spec get_allow_rules(map()) :: [map()]
  def get_allow_rules(context), do: collect_rules(context.always_allow_rules, :allow)

  @doc "Returns all deny rules from the context as typed `PermissionRule` maps."
  @spec get_deny_rules(map()) :: [map()]
  def get_deny_rules(context), do: collect_rules(context.always_deny_rules, :deny)

  @doc "Returns all ask rules from the context as typed `PermissionRule` maps."
  @spec get_ask_rules(map()) :: [map()]
  def get_ask_rules(context), do: collect_rules(context.always_ask_rules, :ask)

  @doc """
  Returns the first always-allow rule that matches the given tool, or `nil`.
  A tool-level match requires no `rule_content` in the rule.
  """
  @spec tool_always_allowed_rule(map(), String.t()) :: map() | nil
  def tool_always_allowed_rule(context, tool_name) do
    Enum.find(get_allow_rules(context), fn rule ->
      rule.rule_value.tool_name == tool_name and is_nil(rule.rule_value.rule_content)
    end)
  end

  @doc "Returns the first deny rule that matches the tool, or `nil`."
  @spec get_deny_rule_for_tool(map(), String.t()) :: map() | nil
  def get_deny_rule_for_tool(context, tool_name) do
    Enum.find(get_deny_rules(context), fn rule ->
      rule.rule_value.tool_name == tool_name and is_nil(rule.rule_value.rule_content)
    end)
  end

  @doc "Returns the first ask rule that matches the tool, or `nil`."
  @spec get_ask_rule_for_tool(map(), String.t()) :: map() | nil
  def get_ask_rule_for_tool(context, tool_name) do
    Enum.find(get_ask_rules(context), fn rule ->
      rule.rule_value.tool_name == tool_name and is_nil(rule.rule_value.rule_content)
    end)
  end

  @doc """
  Checks if a specific agent type is denied via `Agent(agentType)` syntax.
  """
  @spec get_deny_rule_for_agent(map(), String.t(), String.t()) :: map() | nil
  def get_deny_rule_for_agent(context, agent_tool_name, agent_type) do
    Enum.find(get_deny_rules(context), fn rule ->
      rule.rule_value.tool_name == agent_tool_name and
        rule.rule_value.rule_content == agent_type
    end)
  end

  @doc """
  Filters a list of agents to exclude those denied via `Agent(agentType)` syntax.
  """
  @spec filter_denied_agents([map()], map(), String.t()) :: [map()]
  def filter_denied_agents(agents, context, agent_tool_name) do
    denied_types =
      get_deny_rules(context)
      |> Enum.filter(fn r ->
        r.rule_value.tool_name == agent_tool_name and
          not is_nil(r.rule_value.rule_content)
      end)
      |> MapSet.new(& &1.rule_value.rule_content)

    Enum.reject(agents, fn agent -> MapSet.member?(denied_types, agent.agent_type) end)
  end

  @doc """
  Returns a map from rule content strings to their rules for a given tool and
  behaviour.
  """
  @spec get_rule_by_contents_for_tool(map(), String.t(), atom()) :: %{String.t() => map()}
  def get_rule_by_contents_for_tool(context, tool_name, behavior) do
    rules =
      case behavior do
        :allow -> get_allow_rules(context)
        :deny -> get_deny_rules(context)
        :ask -> get_ask_rules(context)
        _ -> []
      end

    rules
    |> Enum.filter(fn r ->
      r.rule_value.tool_name == tool_name and not is_nil(r.rule_value.rule_content)
    end)
    |> Map.new(fn r -> {r.rule_value.rule_content, r} end)
  end

  # ── Permission request message ─────────────────────────────────────────────

  @doc """
  Builds a human-readable permission-request message for the UI.

  The message depends on the `decision_reason` tag.
  """
  @spec create_permission_request_message(String.t(), term()) :: String.t()
  def create_permission_request_message(tool_name, nil) do
    "Claude requested permissions to use #{tool_name}, but you haven't granted it yet."
  end

  def create_permission_request_message(tool_name, {:hook, hook_name, nil}) do
    "Hook '#{hook_name}' requires approval for this #{tool_name} command"
  end

  def create_permission_request_message(tool_name, {:hook, hook_name, reason}) do
    "Hook '#{hook_name}' blocked this action: #{reason}"
  end

  def create_permission_request_message(tool_name, {:rule, rule}) do
    rule_string = PermissionRuleParser.to_string(rule.rule_value)
    source_string = permission_rule_source_display_string(rule.source)
    "Permission rule '#{rule_string}' from #{source_string} requires approval for this #{tool_name} command"
  end

  def create_permission_request_message(tool_name, {:mode, mode}) do
    mode_title = ClaudeCode.Utils.Permissions.PermissionMode.permission_mode_title(mode)
    "Current permission mode (#{mode_title}) requires approval for this #{tool_name} command"
  end

  def create_permission_request_message(_tool_name, {:safety_check, reason, _}) do
    reason
  end

  def create_permission_request_message(_tool_name, {:other, reason}) do
    reason
  end

  def create_permission_request_message(_tool_name, {:working_dir, reason}) do
    reason
  end

  def create_permission_request_message(_tool_name, :sandbox_override) do
    "Run outside of the sandbox"
  end

  def create_permission_request_message(tool_name, {:permission_prompt_tool, prompt_tool_name, _}) do
    "Tool '#{prompt_tool_name}' requires approval for this #{tool_name} command"
  end

  def create_permission_request_message(tool_name, {:subcommand_results, reasons}) do
    needs_approval =
      reasons
      |> Enum.filter(fn {_cmd, result} ->
        Map.get(result, :behavior) in [:ask, :passthrough]
      end)
      |> Enum.map(fn {cmd, _} -> cmd end)

    if needs_approval != [] do
      n = length(needs_approval)
      part_word = if n == 1, do: "part", else: "parts"
      verb = if n == 1, do: "requires", else: "require"
      "This #{tool_name} command contains multiple operations. The following #{n} #{part_word} #{verb} approval: #{Enum.join(needs_approval, ", ")}"
    else
      "This #{tool_name} command contains multiple operations that require approval"
    end
  end

  def create_permission_request_message(_tool_name, {:async_agent, reason}) do
    reason
  end

  def create_permission_request_message(tool_name, {:classifier, _classifier, reason}) do
    "Classifier requires approval for this #{tool_name} command: #{reason}"
  end

  def create_permission_request_message(tool_name, _reason) do
    "Claude requested permissions to use #{tool_name}, but you haven't granted it yet."
  end

  # ── Applying rules from settings to context ────────────────────────────────

  @doc """
  Applies a list of `PermissionRule` structs from settings to the permission
  context, returning an updated context.
  """
  @spec apply_permission_rules_to_permission_context([map()], map()) :: map()
  def apply_permission_rules_to_permission_context(rules, context) do
    Enum.reduce(rules, context, fn rule, ctx ->
      kind = rule_kind_for_behavior(rule.rule_behavior)
      rule_string = PermissionRuleParser.to_string(rule.rule_value)
      source = rule.source

      existing = get_in(ctx, [kind, source]) || []
      put_in(ctx, [kind, source], existing ++ [rule_string])
    end)
  end

  @doc """
  Checks whether a tool has permission to run given the current context.

  Returns `{:allow, decision_reason}`, `{:deny, message, decision_reason}`,
  or `{:ask, decision_reason}`.
  """
  @spec has_permissions_to_use_tool(String.t(), map(), map()) ::
          {:allow, term()} | {:deny, String.t(), term()} | {:ask, term()}
  def has_permissions_to_use_tool(tool_name, _tool_input, context) do
    # 1. Deny rules take precedence
    deny_rule = get_deny_rule_for_tool(context, tool_name)

    if deny_rule do
      reason = {:rule, deny_rule}
      msg = create_permission_request_message(tool_name, reason)
      {:deny, msg, reason}
    else
      check_mode_and_allow_rules(tool_name, context)
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec check_mode_and_allow_rules(String.t(), map()) ::
          {:allow, term()} | {:deny, String.t(), term()} | {:ask, term()}
  defp check_mode_and_allow_rules(tool_name, context) do
    case context.mode do
      :bypass_permissions ->
        {:allow, {:mode, :bypass_permissions}}

      :dont_ask ->
        {:allow, {:mode, :dont_ask}}

      mode ->
        # Check tool-level allow rule
        allow_rule = tool_always_allowed_rule(context, tool_name)

        if allow_rule do
          {:allow, {:rule, allow_rule}}
        else
          # Check tool-level ask rule
          ask_rule = get_ask_rule_for_tool(context, tool_name)

          if ask_rule do
            {:ask, {:rule, ask_rule}}
          else
            # Default mode behaviour
            case mode do
              :plan -> {:ask, {:mode, :plan}}
              _ -> {:ask, nil}
            end
          end
        end
    end
  end

  @spec collect_rules(map(), atom()) :: [map()]
  defp collect_rules(rules_map, behavior) do
    Enum.flat_map(@permission_rule_sources, fn source ->
      rule_strings = Map.get(rules_map, source) || []

      Enum.map(rule_strings, fn rs ->
        %{
          source: source,
          rule_behavior: behavior,
          rule_value: PermissionRuleParser.from_string(rs)
        }
      end)
    end)
  end

  @spec rule_kind_for_behavior(atom()) :: atom()
  defp rule_kind_for_behavior(:allow), do: :always_allow_rules
  defp rule_kind_for_behavior(:deny), do: :always_deny_rules
  defp rule_kind_for_behavior(:ask), do: :always_ask_rules
end
