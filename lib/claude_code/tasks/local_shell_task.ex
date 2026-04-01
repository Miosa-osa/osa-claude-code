defmodule ClaudeCode.Tasks.LocalShellTask do
  @moduledoc """
  Task state and helpers for local shell (bash) tasks.

  Ported from: src/tasks/LocalShellTask/guards.ts,
               src/tasks/LocalShellTask/killShellTasks.ts, and
               src/tasks/LocalShellTask/LocalShellTask.tsx

  A `LocalShellTask` wraps a shell command run via a `ClaudeCode.ShellCommand`
  port.  It:

  * Streams stdout/stderr to `ClaudeCode.Tasks.TaskManager` via the output
    ring buffer.
  * Fires a `task_notification` XML block when the command exits.
  * Supports a stall-watchdog that detects interactive-prompt patterns in the
    tail of the output and enqueues a hint to the model.

  ## Task kinds

  * `:bash`    — ordinary background bash command (default)
  * `:monitor` — streaming monitor script; uses description instead of
                 command in notifications; has a distinct footer-pill label.
  """

  alias ClaudeCode.Tasks.TaskManager

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Subtype of a local shell task."
  @type bash_task_kind :: :bash | :monitor

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns `true` when `task` is a local shell task map.
  """
  @spec local_shell_task?(map()) :: boolean()
  def local_shell_task?(%{type: :local_bash}), do: true
  def local_shell_task?(_), do: false

  @doc """
  Register a new local shell task with the task manager.

  ## Options

  * `:agent_id` – Agent that spawned this task; `nil` for main thread.
  * `:kind`     – `:bash` (default) or `:monitor`.
  * `:tool_use_id` – Tool-use ID for the notification block.
  """
  @spec register(String.t(), String.t(), String.t(), keyword()) :: :ok
  def register(task_id, command, description, opts \\ []) do
    task = %{
      id: task_id,
      type: :local_bash,
      status: :running,
      command: command,
      description: description,
      kind: Keyword.get(opts, :kind, :bash),
      agent_id: Keyword.get(opts, :agent_id),
      tool_use_id: Keyword.get(opts, :tool_use_id),
      is_backgrounded: false,
      completion_status_sent_in_attachment: false,
      last_reported_total_lines: 0,
      result: nil,
      started_at: System.system_time(:millisecond),
      notified: false,
      metadata: %{}
    }

    TaskManager.register_task(task)
  end

  @doc """
  Kill a running shell task.

  Sends `SIGKILL` to the underlying port/process, marks the task as `:killed`,
  and sets `notified: true` so the notification is suppressed (the `StopTask`
  handler emits a direct SDK event instead — see `ClaudeCode.Tasks.StopTask`).
  """
  @spec kill(String.t()) :: :ok
  def kill(task_id) do
    TaskManager.update_task(task_id, fn task ->
      if task.status == :running and local_shell_task?(task) do
        # Signal the port to stop.
        if port = get_in(task, [:metadata, :port]) do
          try do
            Port.close(port)
          rescue
            _ -> :ok
          end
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
  Kill all running shell tasks spawned by the given agent ID.

  Called from the agent's cleanup logic so background processes don't outlive
  the agent that started them.

  Mirrors `killShellTasksForAgent` in `src/tasks/LocalShellTask/killShellTasks.ts`.
  """
  @spec kill_shell_tasks_for_agent(String.t()) :: :ok
  def kill_shell_tasks_for_agent(agent_id) do
    running =
      TaskManager.list_tasks()
      |> Enum.filter(fn task ->
        local_shell_task?(task) and
          task.status == :running and
          Map.get(task, :agent_id) == agent_id
      end)

    for task <- running do
      kill(task.id)
    end

    :ok
  end

  @doc """
  Returns `true` if `tail` looks like an interactive prompt.

  Used by the stall watchdog to decide whether to enqueue a hint to the model.

  Mirrors `looksLikePrompt` in `src/tasks/LocalShellTask/LocalShellTask.tsx`.
  """
  @spec looks_like_prompt(String.t()) :: boolean()
  def looks_like_prompt(tail) do
    last_line =
      tail
      |> String.trim_trailing()
      |> String.split("\n")
      |> List.last("")

    Enum.any?(prompt_patterns(), &Regex.match?(&1, last_line))
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  defp prompt_patterns do
    [
      # (Y/n), (y/N)
      ~r/\(y\/n\)/i,
      # [Y/n], [y/N]
      ~r/\[y\/n\]/i,
      ~r/\(yes\/no\)/i,
      ~r/\b(?:Do you|Would you|Shall I|Are you sure|Ready to)\b.*\? *$/i,
      ~r/Press (any key|Enter)/i,
      ~r/Continue\?/i,
      ~r/Overwrite\?/i
    ]
  end
end
