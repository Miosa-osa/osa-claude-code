defmodule ClaudeCode.Types.Hooks do
  @moduledoc """
  Hook and prompt-request type definitions.

  Ported from src/types/hooks.ts.

  This module contains the Elixir struct/type equivalents of every type in
  the TypeScript source, including hook results, aggregated results, prompt
  elicitation protocol, and the hook callback infrastructure.
  """

  # ---------------------------------------------------------------------------
  # Hook events — canonical list
  # ---------------------------------------------------------------------------

  @hook_events [
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "UserPromptSubmit",
    "SessionStart",
    "SubagentStart",
    "Setup",
    "PermissionDenied",
    "PermissionRequest",
    "Notification",
    "Elicitation",
    "ElicitationResult",
    "CwdChanged",
    "FileChanged",
    "WorktreeCreate",
    "Stop"
  ]

  @doc "All valid hook event names."
  def hook_events, do: @hook_events

  @doc "Returns `true` when `value` is a known hook event string."
  @spec hook_event?(String.t()) :: boolean()
  def hook_event?(value) when is_binary(value), do: value in @hook_events
  def hook_event?(_), do: false

  # ---------------------------------------------------------------------------
  # Prompt elicitation protocol
  # ---------------------------------------------------------------------------

  @typedoc """
  A prompt-elicitation request sent by a hook to ask the user to choose an
  option.

  The `prompt` field holds the request ID (acts as a discriminator).
  """
  @type prompt_request :: %{
          prompt: String.t(),
          message: String.t(),
          options: [prompt_option()]
        }

  @typedoc "A single selectable option in a prompt request."
  @type prompt_option :: %{
          key: String.t(),
          label: String.t(),
          description: String.t() | nil
        }

  @typedoc """
  The user's response to a prompt-elicitation request.

  `prompt_response` echoes the request ID; `selected` holds the chosen key.
  """
  @type prompt_response :: %{
          prompt_response: String.t(),
          selected: String.t()
        }

  # ---------------------------------------------------------------------------
  # Hook-specific output variants
  # ---------------------------------------------------------------------------

  @typedoc "Hook-specific output for PreToolUse events."
  @type pre_tool_use_output :: %{
          hook_event_name: :pre_tool_use,
          permission_decision: :approve | :block | nil,
          permission_decision_reason: String.t() | nil,
          updated_input: map() | nil,
          additional_context: String.t() | nil
        }

  @typedoc "Hook-specific output for UserPromptSubmit events."
  @type user_prompt_submit_output :: %{
          hook_event_name: :user_prompt_submit,
          additional_context: String.t() | nil
        }

  @typedoc "Hook-specific output for SessionStart events."
  @type session_start_output :: %{
          hook_event_name: :session_start,
          additional_context: String.t() | nil,
          initial_user_message: String.t() | nil,
          watch_paths: [String.t()] | nil
        }

  @typedoc "Hook-specific output for Setup events."
  @type setup_output :: %{
          hook_event_name: :setup,
          additional_context: String.t() | nil
        }

  @typedoc "Hook-specific output for SubagentStart events."
  @type subagent_start_output :: %{
          hook_event_name: :subagent_start,
          additional_context: String.t() | nil
        }

  @typedoc "Hook-specific output for PostToolUse events."
  @type post_tool_use_output :: %{
          hook_event_name: :post_tool_use,
          additional_context: String.t() | nil,
          updated_mcp_tool_output: term() | nil
        }

  @typedoc "Hook-specific output for PostToolUseFailure events."
  @type post_tool_use_failure_output :: %{
          hook_event_name: :post_tool_use_failure,
          additional_context: String.t() | nil
        }

  @typedoc "Hook-specific output for PermissionDenied events."
  @type permission_denied_output :: %{
          hook_event_name: :permission_denied,
          retry: boolean() | nil
        }

  @typedoc "Hook-specific output for Notification events."
  @type notification_output :: %{
          hook_event_name: :notification,
          additional_context: String.t() | nil
        }

  @typedoc "Allow decision for PermissionRequest hook output."
  @type permission_request_allow :: %{
          behavior: :allow,
          updated_input: map() | nil,
          updated_permissions: [map()] | nil
        }

  @typedoc "Deny decision for PermissionRequest hook output."
  @type permission_request_deny :: %{
          behavior: :deny,
          message: String.t() | nil,
          interrupt: boolean() | nil
        }

  @typedoc "Hook-specific output for PermissionRequest events."
  @type permission_request_output :: %{
          hook_event_name: :permission_request,
          decision: permission_request_allow() | permission_request_deny()
        }

  @typedoc "Hook-specific output for Elicitation events."
  @type elicitation_output :: %{
          hook_event_name: :elicitation,
          action: :accept | :decline | :cancel | nil,
          content: map() | nil
        }

  @typedoc "Hook-specific output for ElicitationResult events."
  @type elicitation_result_output :: %{
          hook_event_name: :elicitation_result,
          action: :accept | :decline | :cancel | nil,
          content: map() | nil
        }

  @typedoc "Hook-specific output for CwdChanged events."
  @type cwd_changed_output :: %{
          hook_event_name: :cwd_changed,
          watch_paths: [String.t()] | nil
        }

  @typedoc "Hook-specific output for FileChanged events."
  @type file_changed_output :: %{
          hook_event_name: :file_changed,
          watch_paths: [String.t()] | nil
        }

  @typedoc "Hook-specific output for WorktreeCreate events."
  @type worktree_create_output :: %{
          hook_event_name: :worktree_create,
          worktree_path: String.t()
        }

  @typedoc "Union of all hook-specific output types."
  @type hook_specific_output ::
          pre_tool_use_output()
          | user_prompt_submit_output()
          | session_start_output()
          | setup_output()
          | subagent_start_output()
          | post_tool_use_output()
          | post_tool_use_failure_output()
          | permission_denied_output()
          | notification_output()
          | permission_request_output()
          | elicitation_output()
          | elicitation_result_output()
          | cwd_changed_output()
          | file_changed_output()
          | worktree_create_output()

  # ---------------------------------------------------------------------------
  # Sync hook response
  # ---------------------------------------------------------------------------

  @typedoc """
  Synchronous hook response returned in the hook's JSON output.
  """
  @type sync_hook_response :: %{
          continue: boolean() | nil,
          suppress_output: boolean() | nil,
          stop_reason: String.t() | nil,
          decision: :approve | :block | nil,
          reason: String.t() | nil,
          system_message: String.t() | nil,
          hook_specific_output: hook_specific_output() | nil
        }

  # ---------------------------------------------------------------------------
  # Hook JSON output (discriminated union)
  # ---------------------------------------------------------------------------

  @typedoc """
  Async hook response — the hook is still running.
  """
  @type async_hook_response :: %{
          async: true,
          async_timeout: non_neg_integer() | nil
        }

  @typedoc "Union of sync and async hook JSON outputs."
  @type hook_json_output :: async_hook_response() | sync_hook_response()

  @doc "Returns `true` when the hook JSON output represents a synchronous response."
  @spec sync_hook_json_output?(map()) :: boolean()
  def sync_hook_json_output?(%{async: true}), do: false
  def sync_hook_json_output?(_), do: true

  @doc "Returns `true` when the hook JSON output represents an asynchronous response."
  @spec async_hook_json_output?(map()) :: boolean()
  def async_hook_json_output?(%{async: true}), do: true
  def async_hook_json_output?(_), do: false

  # ---------------------------------------------------------------------------
  # Hook callback
  # ---------------------------------------------------------------------------

  @typedoc """
  A callback-based hook implementation.
  """
  @type hook_callback :: %{
          type: :callback,
          callback:
            (map(), String.t() | nil, term(), non_neg_integer() | nil, map() | nil ->
               {:ok, hook_json_output()} | {:error, term()}),
          timeout: non_neg_integer() | nil,
          internal: boolean() | nil
        }

  @typedoc """
  A hook callback matcher — pairs a pattern string with a list of callbacks.
  """
  @type hook_callback_matcher :: %{
          matcher: String.t() | nil,
          hooks: [hook_callback()],
          plugin_name: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Hook progress
  # ---------------------------------------------------------------------------

  @typedoc "Progress update emitted while a hook is running."
  @type hook_progress :: %{
          type: :hook_progress,
          hook_event: String.t(),
          hook_name: String.t(),
          command: String.t(),
          prompt_text: String.t() | nil,
          status_message: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Hook blocking error
  # ---------------------------------------------------------------------------

  @typedoc "Error emitted when a hook blocks execution."
  @type hook_blocking_error :: %{
          blocking_error: String.t(),
          command: String.t()
        }

  # ---------------------------------------------------------------------------
  # Permission request result
  # ---------------------------------------------------------------------------

  @typedoc """
  The result of a `PermissionRequest` hook.
  """
  @type permission_request_result ::
          %{
            behavior: :allow,
            updated_input: map() | nil,
            updated_permissions: [map()] | nil
          }
          | %{
              behavior: :deny,
              message: String.t() | nil,
              interrupt: boolean() | nil
            }

  # ---------------------------------------------------------------------------
  # Hook result
  # ---------------------------------------------------------------------------

  @typedoc """
  Fully-resolved result of running a single hook.
  """
  @type hook_result :: %{
          message: map() | nil,
          system_message: map() | nil,
          blocking_error: hook_blocking_error() | nil,
          outcome: :success | :blocking | :non_blocking_error | :cancelled,
          prevent_continuation: boolean() | nil,
          stop_reason: String.t() | nil,
          permission_behavior: :ask | :deny | :allow | :passthrough | nil,
          hook_permission_decision_reason: String.t() | nil,
          additional_context: String.t() | nil,
          initial_user_message: String.t() | nil,
          updated_input: map() | nil,
          updated_mcp_tool_output: term() | nil,
          permission_request_result: permission_request_result() | nil,
          retry: boolean() | nil
        }

  # ---------------------------------------------------------------------------
  # Aggregated hook result
  # ---------------------------------------------------------------------------

  @typedoc """
  Aggregated result of running multiple hooks for a single event.
  """
  @type aggregated_hook_result :: %{
          message: map() | nil,
          blocking_errors: [hook_blocking_error()] | nil,
          prevent_continuation: boolean() | nil,
          stop_reason: String.t() | nil,
          hook_permission_decision_reason: String.t() | nil,
          permission_behavior: :allow | :ask | :deny | :passthrough | nil,
          additional_contexts: [String.t()] | nil,
          initial_user_message: String.t() | nil,
          updated_input: map() | nil,
          updated_mcp_tool_output: term() | nil,
          permission_request_result: permission_request_result() | nil,
          retry: boolean() | nil
        }
end
