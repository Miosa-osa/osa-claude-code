defmodule ClaudeCode.Utils.Permissions.PermissionResult do
  @moduledoc """
  Permission decision and result types.

  Ported from: src/utils/permissions/PermissionResult.ts
  (core types live in src/types/permissions.ts)

  A permission check on a tool produces a `t:permission_result/0` whose
  `:behavior` field is one of `:allow`, `:deny`, or `:ask`.  The optional
  `:decision_reason` field records why the decision was made, which is used
  for error-message generation and analytics.

  ## Decision reasons

  - `{:rule, rule}` — matched an explicit allow / deny / ask rule
  - `{:mode, mode}` — current permission mode forces this decision
  - `{:safety_check, reason, classifier_approvable}` — failed a safety check
  - `{:working_dir, reason}` — path is outside the allowed working directory
  - `{:hook, hook_name, reason}` — blocked by a pre-tool hook
  - `{:classifier, classifier, reason}` — auto-mode classifier decision
  - `{:other, reason}` — catch-all
  - `{:sandbox_override}` — run requested outside the sandbox
  - `{:permission_prompt_tool, tool_name, result}` — decision from a prompt tool
  - `{:subcommand_results, reasons}` — composite of sub-command results
  - `{:async_agent, reason}` — async agent permission decision
  """

  alias ClaudeCode.Utils.Permissions.PermissionRule

  @type permission_decision_reason ::
          {:rule, PermissionRule.permission_rule()}
          | {:mode, atom()}
          | {:safety_check, reason :: String.t(), classifier_approvable :: boolean()}
          | {:working_dir, reason :: String.t()}
          | {:hook, hook_name :: String.t(), reason :: String.t() | nil}
          | {:classifier, classifier :: String.t(), reason :: String.t()}
          | {:other, reason :: String.t()}
          | :sandbox_override
          | {:permission_prompt_tool, tool_name :: String.t(), result :: map()}
          | {:subcommand_results, reasons :: [{String.t(), map()}]}
          | {:async_agent, reason :: String.t()}

  @type permission_allow_decision :: %{
          behavior: :allow,
          updated_input: map(),
          decision_reason: permission_decision_reason() | nil
        }

  @type permission_ask_decision :: %{
          behavior: :ask,
          decision_reason: permission_decision_reason() | nil
        }

  @type permission_deny_decision :: %{
          behavior: :deny,
          message: String.t(),
          decision_reason: permission_decision_reason() | nil
        }

  @type permission_decision ::
          permission_allow_decision()
          | permission_ask_decision()
          | permission_deny_decision()

  @type permission_metadata :: %{
          rule: PermissionRule.permission_rule() | nil,
          reason: String.t() | nil
        }

  @type permission_result :: %{
          behavior: :allow | :deny | :ask,
          metadata: permission_metadata() | nil,
          decision_reason: permission_decision_reason() | nil
        }

  @doc """
  Returns a human-readable prose description for a permission behaviour.

  Used to construct messages like "this action will be **allowed**".
  """
  @spec rule_behavior_description(:allow | :deny | :ask | atom()) :: String.t()
  def rule_behavior_description(:allow), do: "allowed"
  def rule_behavior_description(:deny), do: "denied"
  def rule_behavior_description(_), do: "asked for confirmation for"
end
