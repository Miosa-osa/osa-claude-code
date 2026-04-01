defmodule ClaudeCode.Tools.TaskGet do
  @moduledoc """
  Retrieve the current status and metadata of a background task by ID.

  Ported from: src/tools/TaskGetTool/TaskGetTool.ts

  Returns the full task entry including status, description, type, timing, and
  any attached metadata.  Use `TaskOutput` to fetch the accumulated stdout/stderr.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Tasks.TaskManager

  @impl ClaudeCode.Tool
  def name, do: "TaskGet"

  @impl ClaudeCode.Tool
  def description do
    """
    Retrieve status and metadata for a background task created by TaskCreate.

    Returns id, type, description, status (pending/running/completed/failed/stopped),
    timing information, exit code, and any error message.

    To read the task's stdout/stderr output use TaskOutput instead.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "task_id" => %{
          "type" => "string",
          "description" => "The ID of the task to retrieve"
        }
      },
      "required" => ["task_id"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"task_id" => id}, _ctx) when is_binary(id) and id != "", do: :ok
  def validate_input(_, _), do: {:error, "task_id is required", 1}

  @impl ClaudeCode.Tool
  def execute(%{"task_id" => id}, _context) do
    case TaskManager.get_task(id) do
      {:ok, task} ->
        result = format_task(task)
        {:ok, ClaudeCode.Tool.ok_result(result)}

      {:error, :not_found} ->
        {:ok, ClaudeCode.Tool.ok_result("Task not found: #{id}")}
    end
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "get status of a background task by ID"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"task_id" => id}), do: id
  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  defp format_task(task) do
    lines = [
      "Task #{task.id}",
      "  Type: #{task.type}",
      "  Status: #{task.status}",
      "  Description: #{task.description}"
    ]

    lines =
      if task.command do
        lines ++ ["  Command: #{task.command}"]
      else
        lines
      end

    lines =
      if task.exit_code != nil do
        lines ++ ["  Exit code: #{task.exit_code}"]
      else
        lines
      end

    lines =
      if task.error do
        lines ++ ["  Error: #{task.error}"]
      else
        lines
      end

    lines =
      if task.started_at do
        lines ++ ["  Started at (monotonic ms): #{task.started_at}"]
      else
        lines
      end

    lines =
      if task.finished_at do
        lines ++ ["  Finished at (monotonic ms): #{task.finished_at}"]
      else
        lines
      end

    Enum.join(lines, "\n")
  end
end
