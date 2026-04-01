defmodule ClaudeCode.Tools.TaskList do
  @moduledoc """
  List all tracked background tasks with their current status.

  Ported from: src/tools/TaskListTool/TaskListTool.ts

  Returns every task that the `TaskManager` is still tracking (recently
  completed tasks are retained for a few minutes before being reaped).

  An optional `status_filter` parameter restricts output to tasks in a
  particular status — useful for "show me only running tasks" queries.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Tasks.TaskManager

  @impl ClaudeCode.Tool
  def name, do: "TaskList"

  @impl ClaudeCode.Tool
  def description do
    """
    List all background tasks tracked in the current session.

    Returns id, type, description, and status for each task.
    Optionally filter by status: pending, running, completed, failed, or stopped.
    Tasks are ordered newest-first.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "status_filter" => %{
          "type" => "string",
          "enum" => ["pending", "running", "completed", "failed", "stopped"],
          "description" => "Only return tasks with this status. Omit to return all tasks."
        }
      }
    }
  end

  @impl ClaudeCode.Tool
  def execute(params, _context) do
    status_filter =
      case Map.get(params, "status_filter") do
        nil -> nil
        s -> String.to_existing_atom(s)
      end

    tasks =
      TaskManager.list_tasks()
      |> filter_by_status(status_filter)

    output =
      if tasks == [] do
        "No tasks found."
      else
        tasks
        |> Enum.map(&format_task_line/1)
        |> Enum.join("\n")
      end

    {:ok, ClaudeCode.Tool.ok_result(output)}
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "list all background tasks"

  # ── Private ───────────────────────────────────────────────────────────────────

  defp filter_by_status(tasks, nil), do: tasks
  defp filter_by_status(tasks, status), do: Enum.filter(tasks, &(&1.status == status))

  defp format_task_line(task) do
    owner = get_in(task.metadata, ["owner"]) || get_in(task.metadata, [:owner])
    owner_str = if owner, do: " (#{owner})", else: ""
    "#{task.id} [#{task.status}] #{task.type} — #{task.description}#{owner_str}"
  end
end
