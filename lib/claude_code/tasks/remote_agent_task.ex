defmodule ClaudeCode.Tasks.RemoteAgentTask do
  @moduledoc """
  Task state and helpers for remote agent (cloud session) tasks.

  Ported from: src/tasks/RemoteAgentTask/RemoteAgentTask.tsx

  A `RemoteAgentTask` represents an agent running in a remote CCR cloud session.
  It is surfaced in the background-task footer pill with a diamond icon (◇/◆)
  and supports an optional ultraplan phase for the ExitPlanMode approval flow.

  ## Ultraplan phases

  When `is_ultraplan: true`, the task can carry an `ultraplan_phase`:

  * `:plan_ready`   – plan is ready and awaiting user approval (◆ filled diamond)
  * `:needs_input`  – waiting for user input (◇ open diamond)
  * `nil`           – plain running (◇ open diamond)
  """

  alias ClaudeCode.Tasks.TaskManager

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Ultraplan approval phase for remote agent tasks."
  @type ultraplan_phase :: :plan_ready | :needs_input | nil

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns `true` when `task` is a remote agent task map.
  """
  @spec remote_agent_task?(map()) :: boolean()
  def remote_agent_task?(%{type: :remote_agent}), do: true
  def remote_agent_task?(_), do: false

  @doc """
  Register a new remote agent task.

  ## Options

  * `:is_ultraplan`     – whether this is an ultraplan session
  * `:ultraplan_phase`  – initial ultraplan phase (`:plan_ready`, `:needs_input`, or `nil`)
  * `:session_id`       – remote session ID
  * `:ws_url`           – WebSocket URL for the remote session
  """
  @spec register(String.t(), String.t(), keyword()) :: :ok
  def register(task_id, description, opts \\ []) do
    task = %{
      id: task_id,
      type: :remote_agent,
      status: :running,
      description: description,
      is_ultraplan: Keyword.get(opts, :is_ultraplan, false),
      ultraplan_phase: Keyword.get(opts, :ultraplan_phase),
      session_id: Keyword.get(opts, :session_id),
      ws_url: Keyword.get(opts, :ws_url),
      is_backgrounded: true,
      started_at: System.system_time(:millisecond),
      notified: false,
      metadata: %{}
    }

    TaskManager.register_task(task)
  end

  @doc """
  Update the ultraplan phase for a remote agent task.
  """
  @spec set_ultraplan_phase(String.t(), ultraplan_phase()) :: :ok
  def set_ultraplan_phase(task_id, phase) do
    TaskManager.update_task(task_id, fn task ->
      %{task | ultraplan_phase: phase}
    end)
  end

  @doc """
  Kill a running remote agent task.

  Sends an abort signal to the associated process and marks the task as killed.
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
  Mark the remote agent task as completed or failed.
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
end
