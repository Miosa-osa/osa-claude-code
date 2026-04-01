defmodule ClaudeCode.Tasks.StopTask do
  @moduledoc """
  Shared logic for stopping a running task.

  Ported from: src/tasks/stopTask.ts

  Used by the TaskStopTool (LLM-invoked) and the SDK `stop_task` control
  request.  Validates that the task exists and is running before delegating
  to `ClaudeCode.Tasks.TaskManager.stop_task/1`.
  """

  alias ClaudeCode.Tasks.TaskManager

  # ── Error types ────────────────────────────────────────────────────────────

  @typedoc """
  Error codes returned by `stop_task/1`:

  * `:not_found`        – no task with that ID exists
  * `:not_running`      – task exists but is not in `:running` status
  * `:unsupported_type` – task type cannot be stopped
  """
  @type stop_error_code :: :not_found | :not_running | :unsupported_type

  @typedoc "Structured error returned when stop fails."
  @type stop_error :: {:error, stop_error_code(), String.t()}

  @typedoc "Success result when a task is stopped."
  @type stop_result :: %{
          task_id: String.t(),
          task_type: atom(),
          command: String.t() | nil
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Look up a task by ID, validate it is running, kill it, and mark it as
  notified.

  Returns `{:ok, result}` on success or `{:error, code, message}` when the
  task cannot be stopped.

  ### Error codes

  | Code              | Meaning                          |
  |-------------------|----------------------------------|
  | `:not_found`      | No task with the given ID        |
  | `:not_running`    | Task exists but is not running   |
  | `:unsupported_type` | Task type cannot be stopped    |

  Mirrors `stopTask` in `src/tasks/stopTask.ts`.
  """
  @spec stop_task(String.t()) :: {:ok, stop_result()} | stop_error()
  def stop_task(task_id) do
    case TaskManager.get_task(task_id) do
      {:error, :not_found} ->
        {:error, :not_found, "No task found with ID: #{task_id}"}

      {:ok, %{status: status}} when status != :running ->
        {:error, :not_running,
         "Task #{task_id} is not running (status: #{status})"}

      {:ok, task} ->
        do_stop(task_id, task)
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  defp do_stop(task_id, task) do
    case TaskManager.stop_task(task_id) do
      :ok ->
        command = extract_command(task)

        result = %{
          task_id: task_id,
          task_type: task.type,
          command: command
        }

        {:ok, result}

      {:error, reason} ->
        {:error, :unsupported_type, "Failed to stop task #{task_id}: #{inspect(reason)}"}
    end
  end

  # Shell tasks expose the raw command; agent-like tasks use description.
  defp extract_command(%{type: :local_bash, command: cmd}), do: cmd
  defp extract_command(%{description: desc}), do: desc
  defp extract_command(_), do: nil
end
