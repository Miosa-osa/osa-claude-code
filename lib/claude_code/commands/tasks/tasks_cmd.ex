defmodule ClaudeCode.Commands.TasksCmd do
  @moduledoc """
  /tasks command — view all background tasks.

  Ported from: src/commands/tasks/tasks.tsx

  The TS source renders a `<BackgroundTasksDialog>` React component that
  lists all background tasks (shell commands, agent sub-tasks, etc.) with
  live status updates. This Elixir port returns the same data in a
  structured format.

  ## Background tasks

  A background task is any task in `TaskManager` that is not a foreground
  (foregrounded_task_id) agent, i.e. the tasks associated with parallel
  `/task` tool invocations, shell commands run in the background, etc.
  """

  alias ClaudeCode.State.Store
  alias ClaudeCode.Tasks.TaskManager

  # ── Types ─────────────────────────────────────────────────────────────────

  @type task_entry :: %{
          id: String.t(),
          type: atom(),
          status: atom(),
          description: String.t() | nil,
          command: String.t() | nil,
          started_at: non_neg_integer() | nil,
          end_time: non_neg_integer() | nil,
          output_preview: String.t() | nil
        }

  @type result :: %{
          tasks: [task_entry()],
          foregrounded_task_id: String.t() | nil
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Return all background tasks and the currently foregrounded task ID.
  """
  @spec call() :: {:ok, result()}
  def call do
    app_state = Store.get()
    all_tasks = TaskManager.list_tasks()

    {:ok,
     %{
       tasks: Enum.map(all_tasks, &to_task_entry/1),
       foregrounded_task_id: app_state.foregrounded_task_id
     }}
  end

  @doc """
  Return a single task by ID.
  """
  @spec get_task(String.t()) :: {:ok, task_entry()} | {:error, :not_found}
  def get_task(task_id) do
    case TaskManager.get_task(task_id) do
      {:ok, task} -> {:ok, to_task_entry(task)}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp to_task_entry(task) do
    %{
      id: task[:id] || "",
      type: task[:type] || :unknown,
      status: task[:status] || :unknown,
      description: task[:description],
      command: task[:command],
      started_at: task[:started_at],
      end_time: task[:end_time],
      output_preview: truncate_output(task[:output])
    }
  end

  # Return the last 200 chars of output as a preview.
  defp truncate_output(nil), do: nil
  defp truncate_output(""), do: nil

  defp truncate_output(output) when is_binary(output) do
    if byte_size(output) > 200 do
      "…" <> binary_part(output, byte_size(output) - 199, 199)
    else
      output
    end
  end
end
