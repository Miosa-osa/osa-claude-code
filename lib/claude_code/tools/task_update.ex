defmodule ClaudeCode.Tools.TaskUpdate do
  @moduledoc """
  Update mutable metadata on a background task.

  Ported from: src/tools/TaskUpdateTool/TaskUpdateTool.ts

  Allows changing the human-readable description and the free-form metadata
  map of any task currently tracked by `ClaudeCode.Tasks.TaskManager`.

  Note: this tool does **not** control task execution state — use `TaskStop` to
  cancel a running task and `TaskCreate` to start new ones.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Tasks.TaskManager

  @impl ClaudeCode.Tool
  def name, do: "TaskUpdate"

  @impl ClaudeCode.Tool
  def description do
    """
    Update the description or metadata of a background task.

    Use this to label tasks with owner information, progress notes, or any
    other structured data you want to track alongside the task.

    To stop a running task use TaskStop.  To read its output use TaskOutput.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "task_id" => %{
          "type" => "string",
          "description" => "The ID of the task to update"
        },
        "description" => %{
          "type" => "string",
          "description" => "New human-readable description for the task"
        },
        "metadata" => %{
          "type" => "object",
          "description" =>
            "Metadata keys to merge into the task. " <>
              "Set a key to null to remove it from the metadata map."
        }
      },
      "required" => ["task_id"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"task_id" => id}, _ctx) when is_binary(id) and id != "", do: :ok
  def validate_input(_, _), do: {:error, "task_id is required", 1}

  @impl ClaudeCode.Tool
  def execute(%{"task_id" => id} = params, _context) do
    description = Map.get(params, "description")
    raw_metadata = Map.get(params, "metadata")

    updates =
      %{}
      |> maybe_put(:description, description)
      |> maybe_put(:metadata, resolve_metadata(id, raw_metadata))

    if updates == %{} do
      {:ok, ClaudeCode.Tool.ok_result("No updates provided for task #{id}.")}
    else
      case TaskManager.update_task(id, updates) do
        :ok ->
          updated_fields = Map.keys(updates) |> Enum.map(&Atom.to_string/1) |> Enum.join(", ")
          {:ok, ClaudeCode.Tool.ok_result("Updated task #{id}: #{updated_fields}")}

        {:error, :not_found} ->
          {:ok, ClaudeCode.Tool.ok_result("Task not found: #{id}")}
      end
    end
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: false

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "update task description or metadata"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"task_id" => id}), do: id
  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  # Merge new metadata values onto existing task metadata, removing nil-valued keys.
  defp resolve_metadata(_id, nil), do: nil

  defp resolve_metadata(id, new_meta) when is_map(new_meta) do
    existing =
      case TaskManager.get_task(id) do
        {:ok, task} -> task.metadata
        _ -> %{}
      end

    Enum.reduce(new_meta, existing, fn {k, v}, acc ->
      if is_nil(v) do
        Map.delete(acc, k)
      else
        Map.put(acc, k, v)
      end
    end)
  end
end
