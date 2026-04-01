defmodule ClaudeCode.Tasks.Types do
  @moduledoc """
  Union of all concrete task state types and background task helpers.

  Ported from: src/tasks/types.ts

  Defines the `TaskState` discriminated union type and the `is_background_task/1`
  predicate that determines whether a task should appear in the footer pill.
  """

  # ── Task state type union ──────────────────────────────────────────────────

  @typedoc """
  Discriminated union of all task state maps. The `:type` key is the
  discriminant; valid values are:

  * `:local_bash`           – LocalShellTask (shell command)
  * `:local_agent`          – LocalAgentTask / LocalMainSessionTask
  * `:remote_agent`         – RemoteAgentTask (cloud session)
  * `:in_process_teammate`  – InProcessTeammateTask
  * `:local_workflow`       – LocalWorkflowTask
  * `:monitor_mcp`          – MonitorMcpTask
  * `:dream`                – DreamTask (auto-dream memory consolidation)
  """
  @type task_state :: map()

  @typedoc """
  Task state types that can appear in the background tasks footer pill.
  In practice the same set as task_state, but typed separately so callers
  that receive a background_task_state can rely on it passing
  `is_background_task/1`.
  """
  @type background_task_state :: map()

  @typedoc "Task status atoms shared across all task types."
  @type task_status :: :pending | :running | :completed | :failed | :killed

  # ── Predicate ─────────────────────────────────────────────────────────────

  @doc """
  Returns `true` when `task` should be shown in the background tasks
  indicator.

  A task is a background task when:
  1. Its status is `:running` or `:pending`.
  2. It has not been explicitly foregrounded (`is_backgrounded != false`).

  Mirrors `isBackgroundTask` in `src/tasks/types.ts`.
  """
  @spec is_background_task(task_state()) :: boolean()
  def is_background_task(%{status: status} = task)
      when status in [:running, :pending] do
    # Foreground tasks (is_backgrounded == false) are not yet background tasks.
    Map.get(task, :is_backgrounded, true) != false
  end

  def is_background_task(_task), do: false

  # ── Task type helpers ──────────────────────────────────────────────────────

  @doc "All valid task type atoms."
  @spec task_types() :: [atom()]
  def task_types,
    do: [:local_bash, :local_agent, :remote_agent, :in_process_teammate, :local_workflow, :monitor_mcp, :dream]

  @doc "Returns `true` when `type` is a known task type atom."
  @spec valid_task_type?(atom()) :: boolean()
  def valid_task_type?(type), do: type in task_types()
end
