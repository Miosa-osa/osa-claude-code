defmodule ClaudeCode.Tools.TodoWrite do
  @moduledoc """
  Manage the session's in-memory todo list.

  Ported from: src/tools/TodoWriteTool/TodoWriteTool.ts

  The model replaces the entire todo list in one call — it sends the full new
  list and this tool stores it in `ClaudeCode.State.Store` under the key
  `todos[session_id]` (or `todos[agent_id]` for sub-agent contexts).

  When all items are marked `"completed"` the list is automatically cleared,
  matching the TypeScript behaviour (empty final state signals completion to the
  TUI).

  ## Todo item schema

  ```
  %{
    "id"      => "1",
    "content" => "Implement the feature",
    "status"  => "pending" | "in_progress" | "completed"
  }
  ```

  ## Enabled condition

  This tool is only active when the V2 task list feature is **not** enabled
  (`ClaudeCode.Utils.Config.todo_v2_enabled?/0` returns false).  When V2 is on,
  the `TaskCreate` / `TaskUpdate` family of tools is used instead.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.State.Store

  @impl ClaudeCode.Tool
  def name, do: "TodoWrite"

  @impl ClaudeCode.Tool
  def description do
    """
    Create and manage a todo list to track tasks for the current session.

    Use this tool proactively to:
    - Break down complex tasks into manageable steps
    - Track progress across multiple operations
    - Ensure no steps are missed in multi-part tasks

    The list persists for the duration of the session. Replace the entire list
    on each call. Clear the list (or mark everything completed) when done.

    Each todo item requires: id (string), content (string), status (pending|in_progress|completed).
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "todos" => %{
          "type" => "array",
          "description" => "The complete updated todo list",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "id" => %{"type" => "string", "description" => "Unique identifier"},
              "content" => %{"type" => "string", "description" => "Task description"},
              "status" => %{
                "type" => "string",
                "enum" => ["pending", "in_progress", "completed"],
                "description" => "Current status"
              }
            },
            "required" => ["id", "content", "status"]
          }
        }
      },
      "required" => ["todos"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"todos" => todos}, _ctx) when is_list(todos) do
    Enum.reduce_while(todos, :ok, fn item, _acc ->
      cond do
        not is_map(item) ->
          {:halt, {:error, "Each todo item must be an object", 1}}

        not (is_binary(Map.get(item, "id")) and Map.get(item, "id") != "") ->
          {:halt, {:error, "Each todo item must have a non-empty string id", 1}}

        not is_binary(Map.get(item, "content")) ->
          {:halt, {:error, "Each todo item must have a string content field", 1}}

        Map.get(item, "status") not in ["pending", "in_progress", "completed"] ->
          {:halt, {:error, "status must be pending, in_progress, or completed", 1}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  def validate_input(_, _), do: {:error, "todos is required", 1}

  @impl ClaudeCode.Tool
  def check_permissions(_params, _context), do: :allow

  @impl ClaudeCode.Tool
  def execute(%{"todos" => todos}, context) do
    todo_key = Map.get(context, :agent_id) || derive_session_key(context)

    all_done = Enum.all?(todos, fn t -> Map.get(t, "status") == "completed" end)
    new_todos = if all_done, do: [], else: todos

    old_todos =
      Store.get_state().todos
      |> Map.get(todo_key, [])

    Store.update_state(fn state ->
      updated_todos = Map.put(state.todos || %{}, todo_key, new_todos)
      %{state | todos: updated_todos}
    end)

    summary = build_summary(old_todos, todos)
    {:ok, ClaudeCode.Tool.ok_result(summary)}
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def strict?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "manage the session task checklist"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"todos" => todos}) when is_list(todos),
    do: "#{length(todos)} items"

  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  defp derive_session_key(context) do
    # Fall back to a process-based key when no session_id is available.
    Map.get(context, :session_id) || inspect(self())
  end

  defp build_summary(old_todos, new_todos) do
    old_count = length(old_todos)
    new_count = length(new_todos)

    completed = Enum.count(new_todos, &(Map.get(&1, "status") == "completed"))
    in_progress = Enum.count(new_todos, &(Map.get(&1, "status") == "in_progress"))
    pending = Enum.count(new_todos, &(Map.get(&1, "status") == "pending"))

    base =
      "Todos have been modified successfully. " <>
        "Ensure that you continue to use the todo list to track your progress. " <>
        "Please proceed with the current tasks if applicable"

    status_line =
      if new_count > 0 do
        "\n\nTodo list: #{new_count} items " <>
          "(#{completed} completed, #{in_progress} in progress, #{pending} pending)"
      else
        if old_count > 0 do
          "\n\nTodo list cleared."
        else
          ""
        end
      end

    base <> status_line
  end
end
