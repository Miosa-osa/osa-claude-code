defmodule ClaudeCode.Constants.Xml do
  @moduledoc """
  XML tag names used throughout the message protocol.

  Ported from: src/constants/xml.ts
  """

  # ── Skill / command metadata ───────────────────────────────────────────

  @doc "XML tag marking the command name in skill metadata."
  def command_name_tag, do: "command-name"

  @doc "XML tag marking the command message in skill metadata."
  def command_message_tag, do: "command-message"

  @doc "XML tag marking command arguments in skill metadata."
  def command_args_tag, do: "command-args"

  # ── Terminal / Bash I/O ────────────────────────────────────────────────

  @doc "Wraps Bash/terminal command input injected into user messages."
  def bash_input_tag, do: "bash-input"

  @doc "Wraps stdout of a Bash command in user messages."
  def bash_stdout_tag, do: "bash-stdout"

  @doc "Wraps stderr of a Bash command in user messages."
  def bash_stderr_tag, do: "bash-stderr"

  @doc "Wraps stdout of a local (non-Bash) command."
  def local_command_stdout_tag, do: "local-command-stdout"

  @doc "Wraps stderr of a local command."
  def local_command_stderr_tag, do: "local-command-stderr"

  @doc "Wraps a caveat attached to a local command output."
  def local_command_caveat_tag, do: "local-command-caveat"

  @doc """
  All terminal-related tags that indicate a message is terminal output rather
  than a user prompt.
  """
  @spec terminal_output_tags() :: [String.t()]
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

  @doc "Tick tag used in streaming."
  def tick_tag, do: "tick"

  # ── Task notifications ─────────────────────────────────────────────────

  @doc "XML tag for background task completion notifications."
  def task_notification_tag, do: "task-notification"

  @doc "XML tag carrying the task ID inside a notification."
  def task_id_tag, do: "task-id"

  @doc "XML tag carrying the tool-use ID inside a notification."
  def tool_use_id_tag, do: "tool-use-id"

  @doc "XML tag carrying the task type inside a notification."
  def task_type_tag, do: "task-type"

  @doc "XML tag for the output file path in a task notification."
  def output_file_tag, do: "output-file"

  @doc "XML tag for the task status in a notification."
  def status_tag, do: "status"

  @doc "XML tag for a summary in a task notification."
  def summary_tag, do: "summary"

  @doc "XML tag for a reason field in a notification."
  def reason_tag, do: "reason"

  @doc "XML tag for a worktree reference."
  def worktree_tag, do: "worktree"

  @doc "XML tag for the worktree path."
  def worktree_path_tag, do: "worktreePath"

  @doc "XML tag for the worktree branch."
  def worktree_branch_tag, do: "worktreeBranch"

  # ── Ultraplan ──────────────────────────────────────────────────────────

  @doc "XML tag for ultraplan mode (remote parallel planning sessions)."
  def ultraplan_tag, do: "ultraplan"

  # ── Remote review ──────────────────────────────────────────────────────

  @doc """
  XML tag wrapping the final output of a remote /review session.

  The local poller extracts the review from this tag.
  """
  def remote_review_tag, do: "remote-review"

  @doc """
  XML tag for run_hunt.sh heartbeat progress.json payloads.

  Echoed every ~10 s; local poller parses the latest for the task-status line.
  """
  def remote_review_progress_tag, do: "remote-review-progress"

  # ── Swarm / inter-agent communication ─────────────────────────────────

  @doc "XML tag for teammate messages (swarm inter-agent communication)."
  def teammate_message_tag, do: "teammate-message"

  # ── External channel messages ──────────────────────────────────────────

  @doc "XML tag for external channel messages."
  def channel_message_tag, do: "channel-message"

  @doc "XML tag identifying the channel inside a channel message."
  def channel_tag, do: "channel"

  # ── Cross-session UDS messages ─────────────────────────────────────────

  @doc "XML tag for cross-session UDS messages (another Claude session's inbox)."
  def cross_session_message_tag, do: "cross-session-message"
end
