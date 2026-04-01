defmodule ClaudeCode.Tasks.LocalAgentTask do
  @moduledoc """
  Task state and helpers for local (in-process) agent tasks.

  Ported from: src/tasks/LocalAgentTask/LocalAgentTask.tsx

  A `LocalAgentTask` represents a sub-agent or backgrounded main-session query
  that runs in the same BEAM node.  It:

  * Receives incremental progress reports (token count, tool count, recent
    activities).
  * Stores up to the most recent messages for the zoomed transcript view.
  * Is notified when it completes, so the model sees a `task_notification`
    XML block in the next assistant turn.

  ## Relation to LocalMainSessionTask

  `LocalMainSessionTask` reuses this task type with `agent_type: "main-session"`.
  See `ClaudeCode.Tasks.LocalMainSessionTask` for the backgrounding / foregrounding
  API.
  """

  alias ClaudeCode.Tasks.TaskManager

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "A single tool activity entry stored for the recent-activities display."
  @type tool_activity :: %{
          tool_name: String.t(),
          input: map(),
          activity_description: String.t() | nil,
          is_search: boolean()
        }

  @typedoc "Progress snapshot for a local agent task."
  @type agent_progress :: %{
          token_count: non_neg_integer(),
          tool_use_count: non_neg_integer(),
          recent_activities: [tool_activity()]
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns `true` when `task` is a local agent task map.
  """
  @spec local_agent_task?(map()) :: boolean()
  def local_agent_task?(%{type: :local_agent}), do: true
  def local_agent_task?(_), do: false

  @doc """
  Register a new local agent task with the task manager.

  Returns the task ID (same as `agent_id`).
  """
  @spec register(String.t(), String.t(), keyword()) :: :ok
  def register(agent_id, prompt, opts \\ []) do
    task = %{
      id: agent_id,
      type: :local_agent,
      status: :running,
      description: Keyword.get(opts, :description, prompt),
      agent_id: agent_id,
      agent_type: Keyword.get(opts, :agent_type, "subagent"),
      prompt: prompt,
      selected_agent: Keyword.get(opts, :selected_agent),
      is_backgrounded: Keyword.get(opts, :is_backgrounded, true),
      retrieved: false,
      last_reported_tool_count: 0,
      last_reported_token_count: 0,
      pending_messages: [],
      retain: false,
      disk_loaded: false,
      messages: [],
      progress: nil,
      started_at: System.system_time(:millisecond),
      notified: false,
      metadata: %{}
    }

    TaskManager.register_task(task)
  end

  @doc """
  Mark a local agent task as completed or failed.

  Enqueues a `task_notification` XML block via the pending-notification queue
  when the task was still backgrounded (not foregrounded by the user).
  """
  @spec complete(String.t(), boolean()) :: :ok
  def complete(task_id, success) do
    status = if success, do: :completed, else: :failed

    TaskManager.update_task(task_id, fn task ->
      %{
        task
        | status: status,
          finished_at: System.system_time(:millisecond)
      }
    end)
  end

  @doc """
  Kill a running local agent task.
  """
  @spec kill(String.t()) :: :ok
  def kill(task_id) do
    TaskManager.update_task(task_id, fn task ->
      if task.status == :running do
        if pid = get_in(task, [:metadata, :abort_pid]) do
          send(pid, :abort)
        end

        %{
          task
          | status: :killed,
            notified: true,
            finished_at: System.system_time(:millisecond)
        }
      else
        task
      end
    end)
  end

  @doc """
  Update the progress snapshot for a running agent task.
  """
  @spec update_progress(String.t(), agent_progress()) :: :ok
  def update_progress(task_id, progress) do
    TaskManager.update_task(task_id, fn task ->
      %{task | progress: progress}
    end)
  end

  @doc """
  Background a local agent task — marks `is_backgrounded: true`.
  """
  @spec background(String.t()) :: :ok
  def background(task_id) do
    TaskManager.update_task(task_id, fn task ->
      %{task | is_backgrounded: true}
    end)
  end
end
