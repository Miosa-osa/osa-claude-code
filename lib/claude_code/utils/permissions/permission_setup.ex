defmodule ClaudeCode.Utils.Permissions.PermissionSetup do
  @moduledoc """
  Permission context initialisation and mode transitions.

  Ported from: src/utils/permissions/permissionSetup.ts

  This module is responsible for:
  - Checking whether a Bash / PowerShell allow rule is "dangerous" for
    auto-mode (would bypass the classifier).
  - Transitioning the permission context between modes, stripping dangerous
    rules when entering auto-mode.
  - Building the initial `ToolPermissionContext` from settings and CLI args.

  ## Dangerous permission rules

  A rule is "dangerous" if it would auto-allow commands that execute arbitrary
  code, bypassing the auto-mode classifier:

  - Tool-level allow (no `rule_content`) — allows ALL commands
  - Prefix rules for interpreters (`python:*`, `node:*`)
  - Wildcard rules matching interpreters (`python*`, `node *`, `python -*`)
  """

  alias ClaudeCode.Utils.Permissions.DangerousPatterns
  alias ClaudeCode.Utils.Permissions.PermissionRuleParser

  @powershell_tool_name "PowerShell"
  @bash_tool_name "Bash"

  @powershell_dangerous_patterns DangerousPatterns.cross_platform_code_exec() ++
                                    [
                                      "pwsh",
                                      "powershell",
                                      "cmd",
                                      "wsl",
                                      "iex",
                                      "invoke-expression",
                                      "icm",
                                      "invoke-command",
                                      "start-process",
                                      "saps",
                                      "start",
                                      "start-job",
                                      "sajb",
                                      "start-threadjob",
                                      "register-objectevent",
                                      "register-engineevent",
                                      "register-wmievent",
                                      "register-scheduledjob",
                                      "new-pssession",
                                      "nsn",
                                      "enter-pssession",
                                      "etsn",
                                      "add-type",
                                      "new-object"
                                    ]

  @doc """
  Returns true if a Bash allow rule is dangerous in auto-mode.

  Dangerous patterns:
  1. Tool-level allow (no `rule_content`) — allows ALL commands
  2. Prefix rules for interpreters (`python:*`, `node:*`)
  3. Wildcard rules matching interpreters (`python*`, `node *`, `python -*`)
  """
  @spec dangerous_bash_permission?(String.t(), String.t() | nil) :: boolean()
  def dangerous_bash_permission?(tool_name, _rule_content) when tool_name != @bash_tool_name,
    do: false

  def dangerous_bash_permission?(_tool_name, nil), do: true
  def dangerous_bash_permission?(_tool_name, ""), do: true

  def dangerous_bash_permission?(_tool_name, rule_content) do
    content = rule_content |> String.trim() |> String.downcase()
    content == "*" or matches_any_dangerous_bash_pattern?(content)
  end

  @doc """
  Returns true if a PowerShell allow rule is dangerous in auto-mode.
  """
  @spec dangerous_powershell_permission?(String.t(), String.t() | nil) :: boolean()
  def dangerous_powershell_permission?(tool_name, _rule_content)
      when tool_name != @powershell_tool_name,
      do: false

  def dangerous_powershell_permission?(_tool_name, nil), do: true
  def dangerous_powershell_permission?(_tool_name, ""), do: true

  def dangerous_powershell_permission?(_tool_name, rule_content) do
    content = rule_content |> String.trim() |> String.downcase()
    content == "*" or matches_any_powershell_pattern?(content)
  end

  @doc """
  Applies the necessary context transformations when transitioning from one
  permission mode to another.

  Currently, entering `:auto` mode strips dangerous allow rules (Bash and
  PowerShell rules that would bypass the classifier).
  """
  @spec transition_permission_mode(map(), atom()) :: map()
  def transition_permission_mode(context, :auto) do
    strip_dangerous_allow_rules(context)
  end

  def transition_permission_mode(context, new_mode) do
    %{context | mode: new_mode}
  end

  @doc """
  Strips allow rules that are dangerous in auto-mode from the context.

  Only affects Bash and PowerShell rules.  Other tool allow rules are left
  untouched.
  """
  @spec strip_dangerous_allow_rules(map()) :: map()
  def strip_dangerous_allow_rules(context) do
    %{
      context
      | mode: :auto,
        always_allow_rules:
          Map.new(context.always_allow_rules, fn {source, rules} ->
            {source, Enum.reject(rules, &dangerous_allow_rule_string?/1)}
          end)
    }
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec dangerous_allow_rule_string?(String.t()) :: boolean()
  defp dangerous_allow_rule_string?(rule_string) do
    %{tool_name: tool_name, rule_content: rule_content} =
      PermissionRuleParser.from_string(rule_string)

    dangerous_bash_permission?(tool_name, rule_content) or
      dangerous_powershell_permission?(tool_name, rule_content)
  end

  @spec matches_any_dangerous_bash_pattern?(String.t()) :: boolean()
  defp matches_any_dangerous_bash_pattern?(content) do
    Enum.any?(DangerousPatterns.dangerous_bash_patterns(), fn pattern ->
      lp = String.downcase(pattern)

      content == lp or
        content == "#{lp}:*" or
        content == "#{lp}*" or
        content == "#{lp} *" or
        (String.starts_with?(content, "#{lp} -") and String.ends_with?(content, "*"))
    end)
  end

  @spec matches_any_powershell_pattern?(String.t()) :: boolean()
  defp matches_any_powershell_pattern?(content) do
    Enum.any?(@powershell_dangerous_patterns, fn pattern ->
      lp = String.downcase(pattern)

      content == lp or
        content == "#{lp}:*" or
        content == "#{lp}*" or
        content == "#{lp} *" or
        (String.starts_with?(content, "#{lp} -") and String.ends_with?(content, "*")) or
        # .exe variant (e.g. python.exe, npm.exe)
        content == "#{lp}.exe" or
        content == "#{lp}.exe:*" or
        content == "#{lp}.exe *"
    end)
  end
end
