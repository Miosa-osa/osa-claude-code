defmodule ClaudeCode.Tools.TaskOutput do
  @moduledoc """
  Read accumulated stdout/stderr output from a background task.

  Ported from: src/tools/TaskOutputTool/TaskOutputTool.tsx

  By default the tool blocks until the task is no longer running (or until
  the timeout expires) so the model can treat it like a synchronous call.
  Pass `block: false` to get a snapshot of whatever has been written so far.

  ## Aliases

  - `AgentOutputTool` — legacy name
  - `BashOutputTool` — legacy name

  ## Parameters

  | Name | Type | Default | Description |
  |------|------|---------|-------------|
  | `task_id` | string | — | Task to query |
  | `block` | boolean | `true` | Wait for completion |
  | `timeout` | integer (ms) | 30 000 | Max wait time when `block` is true |
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Tasks.TaskManager

  # Default and max poll timeouts.
  @default_timeout_ms 30_000
  @max_timeout_ms 600_000

  # Polling interval when blocking.
  @poll_interval_ms 100

  @impl ClaudeCode.Tool
  def name, do: "TaskOutput"

  @impl ClaudeCode.Tool
  def aliases, do: ["AgentOutputTool", "BashOutputTool"]

  @impl ClaudeCode.Tool
  def description do
    """
    Read the stdout/stderr output of a background task by ID.

    When block is true (default) the tool waits up to `timeout` milliseconds for
    the task to finish before returning.  Set block to false to get a snapshot
    of whatever output has accumulated so far without waiting.

    The tool returns the full accumulated output, task status, and — for shell
    tasks — the exit code.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "task_id" => %{
          "type" => "string",
          "description" => "The task ID to get output from"
        },
        "block" => %{
          "type" => "boolean",
          "description" => "Whether to wait for task completion. Defaults to true.",
          "default" => true
        },
        "timeout" => %{
          "type" => "integer",
          "description" => "Max wait time in milliseconds (default 30000, max 600000).",
          "minimum" => 0,
          "maximum" => @max_timeout_ms,
          "default" => @default_timeout_ms
        }
      },
      "required" => ["task_id"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"task_id" => id}, _ctx) when is_binary(id) and id != "", do: :ok
  def validate_input(_, _), do: {:error, "task_id is required", 1}

  @impl ClaudeCode.Tool
  def execute(%{"task_id" => id} = params, context) do
    block = Map.get(params, "block", true)
    timeout_ms = resolve_timeout(params)

    abort_ref = Map.get(context, :abort_ref, :none)

    case TaskManager.get_task(id) do
      {:error, :not_found} ->
        {:ok, ClaudeCode.Tool.ok_result("Task not found: #{id}")}

      {:ok, _task} ->
        if block do
          final_task = wait_for_completion(id, timeout_ms, abort_ref)
          {:ok, ClaudeCode.Tool.ok_result(format_output(final_task, :success))}
        else
          {:ok, task} = TaskManager.get_task(id)
          status = if task.status in [:pending, :running], do: :not_ready, else: :success
          {:ok, ClaudeCode.Tool.ok_result(format_output(task, status))}
        end
    end
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "read output logs from a running or completed background task"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"task_id" => id}), do: id
  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  defp resolve_timeout(params) do
    raw = Map.get(params, "timeout", @default_timeout_ms)
    raw |> max(0) |> min(@max_timeout_ms)
  end

  defp wait_for_completion(id, timeout_ms, abort_ref) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    do_wait(id, deadline, abort_ref)
  end

  defp do_wait(id, deadline, abort_ref) do
    {:ok, task} = TaskManager.get_task(id)

    cond do
      aborted?(abort_ref) ->
        task

      task.status not in [:pending, :running] ->
        task

      System.monotonic_time(:millisecond) >= deadline ->
        task

      true ->
        Process.sleep(@poll_interval_ms)
        do_wait(id, deadline, abort_ref)
    end
  end

  defp aborted?({:ok, pid}), do: not Process.alive?(pid)
  defp aborted?(_), do: false

  defp format_output(task, retrieval_status) do
    output_text = IO.iodata_to_binary(task.output)
    status_label = Atom.to_string(task.status)

    lines = [
      "Task #{task.id} [#{status_label}]",
      "Type: #{task.type}",
      "Description: #{task.description}"
    ]

    lines =
      if task.command do
        lines ++ ["Command: #{task.command}"]
      else
        lines
      end

    lines =
      if task.exit_code != nil do
        lines ++ ["Exit code: #{task.exit_code}"]
      else
        lines
      end

    lines =
      if task.error do
        lines ++ ["Error: #{task.error}"]
      else
        lines
      end

    header = Enum.join(lines, "\n")

    retrieval_note =
      case retrieval_status do
        :timeout -> "\n[Retrieval timed out — task still running]"
        :not_ready -> "\n[Task is still running — partial output below]"
        _ -> ""
      end

    output_section =
      if output_text == "" do
        "\n[No output]"
      else
        "\n\n--- Output ---\n#{output_text}"
      end

    header <> retrieval_note <> output_section
  end
end
