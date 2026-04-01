defmodule ClaudeCode.Tools.TaskStop do
  @moduledoc """
  Stop a running background task.

  Ported from: src/tools/TaskStopTool/TaskStopTool.ts

  Sends a brutal-kill signal to the underlying OS process or OTP Task and
  transitions the task record to `:stopped`.  The accumulated output up to the
  point of cancellation is preserved and can still be fetched with `TaskOutput`.

  Accepts either `task_id` (preferred) or `shell_id` (legacy alias kept for
  backward compatibility with callers that used the deprecated KillShell tool).
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Tasks.TaskManager

  @impl ClaudeCode.Tool
  def name, do: "TaskStop"

  @impl ClaudeCode.Tool
  def aliases, do: ["KillShell"]

  @impl ClaudeCode.Tool
  def description do
    """
    Stop a running background task by its ID.

    After stopping, the task's accumulated output is preserved and can still be
    read via TaskOutput.  No-op if the task has already finished.

    Accepts task_id (preferred) or the legacy shell_id alias.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "task_id" => %{
          "type" => "string",
          "description" => "The ID of the background task to stop"
        },
        "shell_id" => %{
          "type" => "string",
          "description" => "Deprecated alias for task_id (backward compat with KillShell)"
        }
      }
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(params, _ctx) do
    id = Map.get(params, "task_id") || Map.get(params, "shell_id")

    if is_nil(id) or id == "" do
      {:error, "task_id is required", 1}
    else
      :ok
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, _context) do
    id = Map.get(params, "task_id") || Map.get(params, "shell_id")

    case TaskManager.stop_task(id) do
      :ok ->
        case TaskManager.get_task(id) do
          {:ok, task} ->
            msg = "Stopped task #{id} (#{task.type}): #{task.description}"
            {:ok, ClaudeCode.Tool.ok_result(msg)}

          _ ->
            {:ok, ClaudeCode.Tool.ok_result("Stopped task #{id}.")}
        end

      {:error, :not_found} ->
        {:ok, ClaudeCode.Tool.ok_result("No task found with ID: #{id}")}
    end
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: false

  @impl ClaudeCode.Tool
  def destructive?(_), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "kill or cancel a running background task"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"task_id" => id}) when is_binary(id), do: id
  def to_auto_classifier_input(%{"shell_id" => id}) when is_binary(id), do: id
  def to_auto_classifier_input(_), do: ""
end
