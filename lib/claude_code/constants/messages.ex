defmodule ClaudeCode.Constants.Messages do
  @moduledoc """
  Error and UI message string constants.

  Ported from src/constants/messages.ts (which in the TypeScript source
  contains only `NO_CONTENT_MESSAGE`) and from the UI/XML constants in
  src/constants/xml.ts.

  Additional error/display strings used across the codebase are collected
  here as a single canonical location.
  """

  # ---------------------------------------------------------------------------
  # General display messages
  # ---------------------------------------------------------------------------

  @doc "Placeholder displayed when a message block has no content."
  def no_content_message, do: "(no content)"

  # ---------------------------------------------------------------------------
  # XML tag names — command metadata
  # ---------------------------------------------------------------------------

  @doc "XML tag wrapping skill/command name metadata."
  def command_name_tag, do: "command-name"

  @doc "XML tag wrapping the command message body."
  def command_message_tag, do: "command-message"

  @doc "XML tag wrapping command argument text."
  def command_args_tag, do: "command-args"

  # ---------------------------------------------------------------------------
  # XML tag names — terminal I/O
  # ---------------------------------------------------------------------------

  @doc "XML tag wrapping terminal bash input."
  def bash_input_tag, do: "bash-input"

  @doc "XML tag wrapping terminal stdout."
  def bash_stdout_tag, do: "bash-stdout"

  @doc "XML tag wrapping terminal stderr."
  def bash_stderr_tag, do: "bash-stderr"

  @doc "XML tag wrapping local command stdout."
  def local_command_stdout_tag, do: "local-command-stdout"

  @doc "XML tag wrapping local command stderr."
  def local_command_stderr_tag, do: "local-command-stderr"

  @doc "XML tag wrapping local command caveats."
  def local_command_caveat_tag, do: "local-command-caveat"

  @doc """
  All terminal-related XML tags.

  Messages whose content is entirely wrapped in one of these tags are
  terminal output rather than user prompts.
  """
  def terminal_output_tags do
    [
      bash_input_tag(),
      bash_stdout_tag(),
      bash_stderr_tag(),
      local_command_stdout_tag(),
      local_command_stderr_tag(),
      local_command_caveat_tag()
    ]
  end

  @doc "XML tag for per-turn tick annotations."
  def tick_tag, do: "tick"

  # ---------------------------------------------------------------------------
  # XML tag names — task notifications
  # ---------------------------------------------------------------------------

  @doc "XML tag wrapping background task completion notifications."
  def task_notification_tag, do: "task-notification"

  @doc "XML tag for a task identifier."
  def task_id_tag, do: "task-id"

  @doc "XML tag for a tool-use identifier."
  def tool_use_id_tag, do: "tool-use-id"

  @doc "XML tag for the task type."
  def task_type_tag, do: "task-type"

  @doc "XML tag for an output file path."
  def output_file_tag, do: "output-file"

  @doc "XML tag for a status value."
  def status_tag, do: "status"

  @doc "XML tag for a summary text block."
  def summary_tag, do: "summary"

  @doc "XML tag for a reason explanation."
  def reason_tag, do: "reason"

  @doc "XML tag for a worktree descriptor."
  def worktree_tag, do: "worktree"

  @doc "XML tag for a worktree path."
  def worktree_path_tag, do: "worktreePath"

  @doc "XML tag for a worktree branch."
  def worktree_branch_tag, do: "worktreeBranch"

  # ---------------------------------------------------------------------------
  # XML tag names — ultraplan / remote review
  # ---------------------------------------------------------------------------

  @doc "XML tag for ultraplan mode (remote parallel planning sessions)."
  def ultraplan_tag, do: "ultraplan"

  @doc """
  XML tag for remote `/review` results.

  Remote session wraps its final review in this tag; the local poller
  extracts it.
  """
  def remote_review_tag, do: "remote-review"

  @doc """
  XML tag for remote review progress.

  `run_hunt.sh` heartbeat echoes the orchestrator's `progress.json` inside
  this tag every ~10 s.  The local poller parses the latest for the
  task-status line.
  """
  def remote_review_progress_tag, do: "remote-review-progress"

  # ---------------------------------------------------------------------------
  # XML tag names — inter-agent / channel communication
  # ---------------------------------------------------------------------------

  @doc "XML tag for teammate messages (swarm inter-agent communication)."
  def teammate_message_tag, do: "teammate-message"

  @doc "XML tag for external channel messages."
  def channel_message_tag, do: "channel-message"

  @doc "XML tag for the channel identifier."
  def channel_tag, do: "channel"

  @doc "XML tag for cross-session UDS messages (another Claude session's inbox)."
  def cross_session_message_tag, do: "cross-session-message"

  # ---------------------------------------------------------------------------
  # XML tag names — fork boilerplate
  # ---------------------------------------------------------------------------

  @doc """
  XML tag wrapping the rules/format boilerplate in a fork child's first
  message.

  Lets the transcript renderer collapse the boilerplate and show only the
  directive.
  """
  def fork_boilerplate_tag, do: "fork-boilerplate"

  @doc """
  Prefix before the directive text in fork boilerplate.

  Keep in sync across `buildChildMessage` (generates) and
  `UserForkBoilerplateMessage` (parses) in the TypeScript source.
  """
  def fork_directive_prefix, do: "Your directive: "

  # ---------------------------------------------------------------------------
  # Common slash-command argument patterns
  # ---------------------------------------------------------------------------

  @doc "Common argument patterns for slash commands that show help."
  def common_help_args, do: ["help", "-h", "--help"]

  @doc "Common argument patterns for slash commands that show current state/info."
  def common_info_args do
    ["list", "show", "display", "current", "view", "get", "check", "describe",
     "print", "version", "about", "status", "?"]
  end
end
