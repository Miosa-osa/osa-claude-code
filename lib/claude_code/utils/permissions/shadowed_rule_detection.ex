defmodule ClaudeCode.Utils.Permissions.ShadowedRuleDetection do
  @moduledoc """
  Detection of unreachable ("shadowed") permission rules.

  Ported from: src/utils/permissions/shadowedRuleDetection.ts

  A permission rule is "shadowed" (unreachable) when a higher-priority rule
  prevents it from ever matching:

  - **Deny-shadowed**: A tool-wide deny rule (e.g. `Bash` in the deny list)
    causes the tool to always be denied, so any specific allow rule for that
    tool (e.g. `Bash(ls:*)`) can never be reached.

  - **Ask-shadowed**: A tool-wide ask rule causes the user to always be
    prompted, so a specific allow rule that would skip the prompt is
    unreachable.  Exception: when the sandbox auto-allow is enabled *and* the
    ask rule comes from personal settings (not shared settings), the sandbox
    will handle it — no shadow is reported.

  ## Shared vs personal settings sources

  Shared sources: `:project_settings`, `:policy_settings`, `:command`
  Personal sources: everything else

  Shadowing warnings for shared settings are always reported because other
  team members may not have the same sandbox configuration.
  """

  alias ClaudeCode.Utils.Permissions.PermissionRule

  @type shadow_type :: :ask | :deny

  @type unreachable_rule :: %{
          rule: PermissionRule.permission_rule(),
          reason: String.t(),
          shadowed_by: PermissionRule.permission_rule(),
          shadow_type: shadow_type(),
          fix: String.t()
        }

  @type detect_options :: %{
          sandbox_auto_allow_enabled: boolean()
        }

  @shared_sources [:project_settings, :policy_settings, :command]

  @doc "Returns true if the source is a shared (team-visible) settings source."
  @spec shared_setting_source?(PermissionRule.permission_rule_source()) :: boolean()
  def shared_setting_source?(source) do
    source in @shared_sources
  end

  @doc """
  Detects all unreachable permission rules in the given context.

  Checks:
  1. Allow rules shadowed by a tool-wide deny rule (more severe — fully blocked)
  2. Allow rules shadowed by a tool-wide ask rule (always prompts)

  Returns a list of `t:unreachable_rule/0` structs for any shadowed rules.
  """
  @spec detect_unreachable_rules(map(), detect_options()) :: [unreachable_rule()]
  def detect_unreachable_rules(context, options) do
    allow_rules = get_allow_rules(context)
    ask_rules = get_ask_rules(context)
    deny_rules = get_deny_rules(context)

    Enum.flat_map(allow_rules, fn allow_rule ->
      # Check deny shadowing first (more severe)
      deny_result = allow_rule_shadowed_by_deny?(allow_rule, deny_rules)

      if deny_result != :not_shadowed do
        {shadowing_rule} = deny_result
        shadow_source = format_source(shadowing_rule.source)

        [
          %{
            rule: allow_rule,
            reason:
              "Blocked by \"#{shadowing_rule.rule_value.tool_name}\" deny rule (from #{shadow_source})",
            shadowed_by: shadowing_rule,
            shadow_type: :deny,
            fix: generate_fix(:deny, shadowing_rule, allow_rule)
          }
        ]
      else
        ask_result = allow_rule_shadowed_by_ask?(allow_rule, ask_rules, options)

        if ask_result != :not_shadowed do
          {shadowing_rule} = ask_result
          shadow_source = format_source(shadowing_rule.source)

          [
            %{
              rule: allow_rule,
              reason:
                "Shadowed by \"#{shadowing_rule.rule_value.tool_name}\" ask rule (from #{shadow_source})",
              shadowed_by: shadowing_rule,
              shadow_type: :ask,
              fix: generate_fix(:ask, shadowing_rule, allow_rule)
            }
          ]
        else
          []
        end
      end
    end)
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  # Returns `{shadowing_rule}` or `:not_shadowed`
  @spec allow_rule_shadowed_by_deny?(
          PermissionRule.permission_rule(),
          [PermissionRule.permission_rule()]
        ) :: {PermissionRule.permission_rule()} | :not_shadowed
  defp allow_rule_shadowed_by_deny?(allow_rule, deny_rules) do
    tool_name = allow_rule.rule_value.tool_name
    rule_content = allow_rule.rule_value.rule_content

    # Only specific-content rules can be shadowed
    if is_nil(rule_content) do
      :not_shadowed
    else
      case Enum.find(deny_rules, fn dr ->
             dr.rule_value.tool_name == tool_name and
               is_nil(dr.rule_value.rule_content)
           end) do
        nil -> :not_shadowed
        shadowing_rule -> {shadowing_rule}
      end
    end
  end

  # Returns `{shadowing_rule}` or `:not_shadowed`
  @spec allow_rule_shadowed_by_ask?(
          PermissionRule.permission_rule(),
          [PermissionRule.permission_rule()],
          detect_options()
        ) :: {PermissionRule.permission_rule()} | :not_shadowed
  defp allow_rule_shadowed_by_ask?(allow_rule, ask_rules, options) do
    tool_name = allow_rule.rule_value.tool_name
    rule_content = allow_rule.rule_value.rule_content

    if is_nil(rule_content) do
      :not_shadowed
    else
      case Enum.find(ask_rules, fn ar ->
             ar.rule_value.tool_name == tool_name and
               is_nil(ar.rule_value.rule_content)
           end) do
        nil ->
          :not_shadowed

        shadowing_ask_rule ->
          # Sandbox exception: if sandbox auto-allow is enabled and the ask rule is
          # from personal settings, the sandbox handles it — don't report shadowing.
          if tool_name == "Bash" and options.sandbox_auto_allow_enabled and
               not shared_setting_source?(shadowing_ask_rule.source) do
            :not_shadowed
          else
            {shadowing_ask_rule}
          end
      end
    end
  end

  @spec get_allow_rules(map()) :: [PermissionRule.permission_rule()]
  defp get_allow_rules(context) do
    collect_rules(context.always_allow_rules, :allow)
  end

  @spec get_deny_rules(map()) :: [PermissionRule.permission_rule()]
  defp get_deny_rules(context) do
    collect_rules(context.always_deny_rules, :deny)
  end

  @spec get_ask_rules(map()) :: [PermissionRule.permission_rule()]
  defp get_ask_rules(context) do
    collect_rules(context.always_ask_rules, :ask)
  end

  @spec collect_rules(map(), atom()) :: [PermissionRule.permission_rule()]
  defp collect_rules(rules_map, behavior) do
    alias ClaudeCode.Utils.Permissions.PermissionRuleParser

    Enum.flat_map(rules_map, fn {source, rule_strings} ->
      Enum.map(rule_strings, fn rs ->
        %{
          source: source,
          rule_behavior: behavior,
          rule_value: PermissionRuleParser.from_string(rs)
        }
      end)
    end)
  end

  @spec format_source(atom()) :: String.t()
  defp format_source(source) do
    ClaudeCode.Utils.Permissions.Permissions.permission_rule_source_display_string(source)
  rescue
    _ -> Atom.to_string(source)
  end

  @spec generate_fix(shadow_type(), PermissionRule.permission_rule(), PermissionRule.permission_rule()) ::
          String.t()
  defp generate_fix(shadow_type, shadowing_rule, shadowed_rule) do
    shadowing_source = format_source(shadowing_rule.source)
    shadowed_source = format_source(shadowed_rule.source)
    tool_name = shadowing_rule.rule_value.tool_name

    if shadow_type == :deny do
      "Remove the \"#{tool_name}\" deny rule from #{shadowing_source}, or remove the specific allow rule from #{shadowed_source}"
    else
      "Remove the \"#{tool_name}\" ask rule from #{shadowing_source}, or remove the specific allow rule from #{shadowed_source}"
    end
  end
end
