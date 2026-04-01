defmodule ClaudeCode.Tools.TaskCreate do
  @moduledoc """
  Create a background task (shell command, agent, or arbitrary async work).

  Ported from: src/tools/TaskCreateTool/TaskCreateTool.ts

  The created task is started immediately under `ClaudeCode.Tasks.Supervisor`
  via `ClaudeCode.Tasks.TaskManager`.  The model receives the stable task ID it
  can later hand to `TaskOutput`, `TaskGet`, `TaskUpdate`, or `TaskStop`.

  ## Input

  - `description` (required) — what the task does; shown in the task list.
  - `type` — `"shell"` (default), `"agent"`, or `"dream"`.
  - `command` — shell command to execute (`:shell` tasks only).
  - `working_directory` — cwd for the shell command; defaults to session cwd.
  - `timeout_ms` — hard kill timeout in milliseconds.
  - `metadata` — arbitrary map attached to the task.

  ## Output

  Returns `%{"task_id" => id, "status" => "running"}`.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Tasks.TaskManager

  @impl ClaudeCode.Tool
  def name, do: "TaskCreate"

  @impl ClaudeCode.Tool
  def description do
    """
    Create and start a background task — a shell command, sub-agent run, or
    arbitrary async work — and immediately return its ID for tracking.

    Use TaskOutput to read its output, TaskGet to inspect status, TaskUpdate to
    change its description, and TaskStop to cancel it before completion.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "description" => %{
          "type" => "string",
          "description" => "Human-readable description of the task"
        },
        "type" => %{
          "type" => "string",
          "enum" => ["shell", "agent", "dream"],
          "description" => "Task type. Defaults to \"shell\".",
          "default" => "shell"
        },
        "command" => %{
          "type" => "string",
          "description" => "Shell command to execute (required for shell tasks)"
        },
        "working_directory" => %{
          "type" => "string",
          "description" => "Working directory for shell tasks. Defaults to session cwd."
        },
        "timeout_ms" => %{
          "type" => "integer",
          "description" => "Hard timeout in milliseconds. Omit for no timeout.",
          "minimum" => 1
        },
        "metadata" => %{
          "type" => "object",
          "description" => "Arbitrary metadata to attach to the task"
        }
      },
      "required" => ["description"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    description = Map.get(params, "description", "")

    if String.trim(description) == "" do
      {:error, "description must not be empty", 1}
    else
      task_type = Map.get(params, "type", "shell")

      if task_type == "shell" and is_nil(Map.get(params, "command")) do
        {:error, "command is required for shell tasks", 1}
      else
        :ok
      end
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    description = Map.get(params, "description", "")
    task_type = parse_type(Map.get(params, "type", "shell"))
    command = Map.get(params, "command")
    working_directory = Map.get(params, "working_directory") || Map.get(context, :working_directory)
    timeout_ms = Map.get(params, "timeout_ms")
    metadata = Map.get(params, "metadata", %{})

    create_params =
      %{
        type: task_type,
        description: description,
        command: command,
        working_directory: working_directory,
        metadata: metadata
      }
      |> maybe_add(:timeout_ms, timeout_ms)

    case TaskManager.create_task(create_params) do
      {:ok, id} ->
        output = %{
          "task_id" => id,
          "description" => description,
          "type" => Atom.to_string(task_type),
          "status" => "running"
        }

        {:ok, ClaudeCode.Tool.ok_result(format_result(output))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: false

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "start a background shell command or async task"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"command" => cmd}) when is_binary(cmd), do: cmd
  def to_auto_classifier_input(%{"description" => d}) when is_binary(d), do: d
  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  defp parse_type("agent"), do: :agent
  defp parse_type("dream"), do: :dream
  defp parse_type(_), do: :shell

  defp maybe_add(map, _key, nil), do: map
  defp maybe_add(map, key, val), do: Map.put(map, key, val)

  defp format_result(%{"task_id" => id, "description" => desc, "type" => type}) do
    "Task #{id} started (#{type}): #{desc}"
  end
end
