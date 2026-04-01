defmodule ClaudeCode.Types.Permissions do
  @moduledoc """
  Permission type definitions.

  Ported from src/types/permissions.ts.

  This module is types-only: it contains `@type` declarations, module
  attributes for the valid atom sets, and small pure helper functions.
  No I/O or runtime side-effects are performed here.
  """

  # ---------------------------------------------------------------------------
  # Permission modes
  # ---------------------------------------------------------------------------

  @typedoc """
  Permission modes that are exposed to external callers (settings.json,
  `--permission-mode` CLI flag, conversation recovery).
  """
  @type external_permission_mode ::
          :accept_edits
          | :bypass_permissions
          | :default
          | :dont_ask
          | :plan

  @typedoc """
  Full set of internal permission modes, including the modes that are only
  used inside the runtime (`:auto`, `:bubble`).
  """
  @type internal_permission_mode :: external_permission_mode() | :auto | :bubble

  @typedoc "Alias for the full internal permission mode union."
  @type permission_mode :: internal_permission_mode()

  @external_permission_modes [:accept_edits, :bypass_permissions, :default, :dont_ask, :plan]

  @doc "All user-addressable (external) permission modes."
  def external_permission_modes, do: @external_permission_modes

  @doc """
  Runtime permission modes (user-addressable).

  Includes `:auto` when the `TRANSCRIPT_CLASSIFIER` feature is active.
  The base list matches `EXTERNAL_PERMISSION_MODES` in the TypeScript source.
  """
  def internal_permission_modes(opts \\ []) do
    if Keyword.get(opts, :transcript_classifier_enabled, false) do
      @external_permission_modes ++ [:auto]
    else
      @external_permission_modes
    end
  end

  # ---------------------------------------------------------------------------
  # Permission behaviours
  # ---------------------------------------------------------------------------

  @typedoc "The three possible permission behaviours."
  @type permission_behavior :: :allow | :deny | :ask

  # ---------------------------------------------------------------------------
  # Permission rule source
  # ---------------------------------------------------------------------------

  @typedoc """
  Where a permission rule originated from.
  """
  @type permission_rule_source ::
          :user_settings
          | :project_settings
          | :local_settings
          | :flag_settings
          | :policy_settings
          | :cli_arg
          | :command
          | :session

  # ---------------------------------------------------------------------------
  # Permission rule value
  # ---------------------------------------------------------------------------

  @typedoc """
  The value of a permission rule — specifies which tool and optional content
  pattern.
  """
  @type permission_rule_value :: %{
          tool_name: String.t(),
          rule_content: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Permission rule
  # ---------------------------------------------------------------------------

  @typedoc "A permission rule with its source and behaviour."
  @type permission_rule :: %{
          source: permission_rule_source(),
          rule_behavior: permission_behavior(),
          rule_value: permission_rule_value()
        }

  # ---------------------------------------------------------------------------
  # Permission update destination
  # ---------------------------------------------------------------------------

  @typedoc "Where a permission update should be persisted."
  @type permission_update_destination ::
          :user_settings
          | :project_settings
          | :local_settings
          | :session
          | :cli_arg

  # ---------------------------------------------------------------------------
  # Permission updates (discriminated union)
  # ---------------------------------------------------------------------------

  @typedoc """
  Discriminated union of permission update operations.
  """
  @type permission_update ::
          %{
            type: :add_rules,
            destination: permission_update_destination(),
            rules: [permission_rule_value()],
            behavior: permission_behavior()
          }
          | %{
              type: :replace_rules,
              destination: permission_update_destination(),
              rules: [permission_rule_value()],
              behavior: permission_behavior()
            }
          | %{
              type: :remove_rules,
              destination: permission_update_destination(),
              rules: [permission_rule_value()],
              behavior: permission_behavior()
            }
          | %{
              type: :set_mode,
              destination: permission_update_destination(),
              mode: external_permission_mode()
            }
          | %{
              type: :add_directories,
              destination: permission_update_destination(),
              directories: [String.t()]
            }
          | %{
              type: :remove_directories,
              destination: permission_update_destination(),
              directories: [String.t()]
            }

  # ---------------------------------------------------------------------------
  # Additional working directory
  # ---------------------------------------------------------------------------

  @typedoc """
  Source of an additional working-directory permission.

  Semantically equivalent to `permission_rule_source` but kept separate for
  clarity and potential future divergence.
  """
  @type working_directory_source :: permission_rule_source()

  @typedoc "An additional directory included in the permission scope."
  @type additional_working_directory :: %{
          path: String.t(),
          source: working_directory_source()
        }

  # ---------------------------------------------------------------------------
  # Permission decisions
  # ---------------------------------------------------------------------------

  @typedoc "Minimal command shape for permission metadata."
  @type permission_command_metadata :: %{
          name: String.t(),
          description: String.t() | nil
        }

  @typedoc "Metadata attached to a permission decision."
  @type permission_metadata :: %{command: permission_command_metadata()} | nil

  @typedoc """
  Classifier usage statistics.
  """
  @type classifier_usage :: %{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_input_tokens: non_neg_integer(),
          cache_creation_input_tokens: non_neg_integer()
        }

  @typedoc "A pending classifier check that will run asynchronously."
  @type pending_classifier_check :: %{
          command: String.t(),
          cwd: String.t(),
          descriptions: [String.t()]
        }

  @typedoc "Result when permission is granted."
  @type permission_allow_decision :: %{
          behavior: :allow,
          updated_input: map() | nil,
          user_modified: boolean() | nil,
          decision_reason: permission_decision_reason() | nil,
          tool_use_id: String.t() | nil,
          accept_feedback: String.t() | nil,
          content_blocks: [map()] | nil
        }

  @typedoc "Result when the user should be prompted."
  @type permission_ask_decision :: %{
          behavior: :ask,
          message: String.t(),
          updated_input: map() | nil,
          decision_reason: permission_decision_reason() | nil,
          suggestions: [permission_update()] | nil,
          blocked_path: String.t() | nil,
          metadata: permission_metadata(),
          is_bash_security_check_for_misparsing: boolean() | nil,
          pending_classifier_check: pending_classifier_check() | nil,
          content_blocks: [map()] | nil
        }

  @typedoc "Result when permission is denied."
  @type permission_deny_decision :: %{
          behavior: :deny,
          message: String.t(),
          decision_reason: permission_decision_reason(),
          tool_use_id: String.t() | nil
        }

  @typedoc "A permission decision — allow, ask, or deny."
  @type permission_decision ::
          permission_allow_decision()
          | permission_ask_decision()
          | permission_deny_decision()

  @typedoc """
  Permission result with an additional `:passthrough` option.
  """
  @type permission_result ::
          permission_decision()
          | %{
              behavior: :passthrough,
              message: String.t(),
              decision_reason: permission_decision_reason() | nil,
              suggestions: [permission_update()] | nil,
              blocked_path: String.t() | nil,
              pending_classifier_check: pending_classifier_check() | nil
            }

  # ---------------------------------------------------------------------------
  # Permission decision reasons (discriminated union)
  # ---------------------------------------------------------------------------

  @typedoc """
  Explanation of why a permission decision was made.
  """
  @type permission_decision_reason ::
          %{type: :rule, rule: permission_rule()}
          | %{type: :mode, mode: permission_mode()}
          | %{type: :subcommand_results, reasons: %{String.t() => permission_result()}}
          | %{
              type: :permission_prompt_tool,
              permission_prompt_tool_name: String.t(),
              tool_result: term()
            }
          | %{
              type: :hook,
              hook_name: String.t(),
              hook_source: String.t() | nil,
              reason: String.t() | nil
            }
          | %{type: :async_agent, reason: String.t()}
          | %{
              type: :sandbox_override,
              reason: :excluded_command | :dangerously_disable_sandbox
            }
          | %{type: :classifier, classifier: String.t(), reason: String.t()}
          | %{type: :working_dir, reason: String.t()}
          | %{
              type: :safety_check,
              reason: String.t(),
              classifier_approvable: boolean()
            }
          | %{type: :other, reason: String.t()}

  # ---------------------------------------------------------------------------
  # Bash classifier types
  # ---------------------------------------------------------------------------

  @typedoc "Result from the bash classifier."
  @type classifier_result :: %{
          matches: boolean(),
          matched_description: String.t() | nil,
          confidence: :high | :medium | :low,
          reason: String.t()
        }

  @typedoc "Behaviour decided by the bash classifier."
  @type classifier_behavior :: :deny | :ask | :allow

  @typedoc "Full result from the YOLO (auto-mode) classifier."
  @type yolo_classifier_result :: %{
          thinking: String.t() | nil,
          should_block: boolean(),
          reason: String.t(),
          unavailable: boolean() | nil,
          transcript_too_long: boolean() | nil,
          model: String.t(),
          usage: classifier_usage() | nil,
          duration_ms: non_neg_integer() | nil,
          prompt_lengths:
            %{
              system_prompt: non_neg_integer(),
              tool_calls: non_neg_integer(),
              user_prompts: non_neg_integer()
            }
            | nil,
          error_dump_path: String.t() | nil,
          stage: :fast | :thinking | nil,
          stage1_usage: classifier_usage() | nil,
          stage1_duration_ms: non_neg_integer() | nil,
          stage1_request_id: String.t() | nil,
          stage1_msg_id: String.t() | nil,
          stage2_usage: classifier_usage() | nil,
          stage2_duration_ms: non_neg_integer() | nil,
          stage2_request_id: String.t() | nil,
          stage2_msg_id: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Permission explainer types
  # ---------------------------------------------------------------------------

  @typedoc "Risk level for permission explanations."
  @type risk_level :: :low | :medium | :high

  @typedoc "Human-readable explanation of a permission decision."
  @type permission_explanation :: %{
          risk_level: risk_level(),
          explanation: String.t(),
          reasoning: String.t(),
          risk: String.t()
        }

  # ---------------------------------------------------------------------------
  # Tool permission context
  # ---------------------------------------------------------------------------

  @typedoc "Mapping of permission rules grouped by their source."
  @type tool_permission_rules_by_source :: %{
          optional(permission_rule_source()) => [String.t()]
        }

  @typedoc """
  Context needed for permission checking in tools.
  """
  @type tool_permission_context :: %{
          mode: permission_mode(),
          additional_working_directories: %{String.t() => additional_working_directory()},
          always_allow_rules: tool_permission_rules_by_source(),
          always_deny_rules: tool_permission_rules_by_source(),
          always_ask_rules: tool_permission_rules_by_source(),
          is_bypass_permissions_mode_available: boolean(),
          stripped_dangerous_rules: tool_permission_rules_by_source() | nil,
          should_avoid_permission_prompts: boolean() | nil,
          await_automated_checks_before_dialog: boolean() | nil,
          pre_plan_mode: permission_mode() | nil
        }

  # ---------------------------------------------------------------------------
  # Guard helpers
  # ---------------------------------------------------------------------------

  @doc "Returns `true` when `mode` is a valid external permission mode atom."
  @spec external_permission_mode?(term()) :: boolean()
  def external_permission_mode?(mode) when mode in @external_permission_modes, do: true
  def external_permission_mode?(_), do: false

  @doc "Returns `true` when `behavior` is a valid permission behaviour atom."
  @spec permission_behavior?(term()) :: boolean()
  def permission_behavior?(b) when b in [:allow, :deny, :ask], do: true
  def permission_behavior?(_), do: false
end
