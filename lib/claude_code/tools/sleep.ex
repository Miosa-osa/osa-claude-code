defmodule ClaudeCode.Tools.Sleep do
  @moduledoc """
  Pause execution for a specified number of milliseconds.

  Ported from: src/tools/SleepTool/prompt.ts

  Key behaviours:
  - Wraps `Process.sleep/1` so the model can explicitly wait without holding a
    shell process (unlike `Bash(sleep ...)`).
  - The user can interrupt sleep at any time via the normal abort mechanism;
    `ClaudeCode.Tool.aborted?/1` is polled in short ticks so the tool responds
    to cancellation within approximately 250 ms.
  - Minimum sleep is 0 ms; the maximum is capped at 5 minutes (300 000 ms) to
    prevent indefinite blocking.
  - Sleep can be called concurrently with other tools — it does not hold any
    shared resource.
  - Each wake-up costs an API round-trip.  Prefer longer single sleeps over
    many short ones to avoid prompt cache misses.
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  @max_sleep_ms 300_000

  # Granularity of the abort-check loop.
  @tick_ms 250

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Sleep"

  @impl ClaudeCode.Tool
  def description do
    """
    Wait for a specified duration.

    Use this when the user tells you to sleep or rest, when you have nothing to do, \
    or when you're waiting for something.

    You can call this concurrently with other tools — it won't interfere with them.

    Prefer this over `Bash(sleep ...)` — it doesn't hold a shell process.

    Duration is specified in milliseconds.  Maximum: #{@max_sleep_ms} ms (5 minutes).
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "duration_ms" => %{
          "type" => "integer",
          "description" => "Duration to sleep in milliseconds",
          "minimum" => 0,
          "maximum" => @max_sleep_ms
        }
      },
      "required" => ["duration_ms"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"duration_ms" => ms}, _context) when is_integer(ms) do
    cond do
      ms < 0 ->
        {:error, "duration_ms must be >= 0", 1}

      ms > @max_sleep_ms ->
        {:error,
         "duration_ms must be <= #{@max_sleep_ms} (5 minutes). " <>
           "Got: #{ms}",
         2}

      true ->
        :ok
    end
  end

  def validate_input(_params, _context) do
    {:error, "duration_ms (integer) is required", 1}
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, _context), do: :allow

  @impl ClaudeCode.Tool
  def execute(%{"duration_ms" => duration_ms}, context) do
    clamped = min(duration_ms, @max_sleep_ms) |> max(0)
    start_ms = System.monotonic_time(:millisecond)
    do_sleep(clamped, start_ms, context)
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "pause execution, wait, sleep for a duration"

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp do_sleep(remaining_ms, start_ms, _context) when remaining_ms <= 0 do
    elapsed = System.monotonic_time(:millisecond) - start_ms
    {:ok, ClaudeCode.Tool.ok_result("Slept for #{elapsed} ms")}
  end

  defp do_sleep(remaining_ms, start_ms, context) do
    if ClaudeCode.Tool.aborted?(context) do
      elapsed = System.monotonic_time(:millisecond) - start_ms
      {:ok, ClaudeCode.Tool.ok_result("Sleep interrupted after #{elapsed} ms")}
    else
      tick = min(remaining_ms, @tick_ms)
      Process.sleep(tick)
      do_sleep(remaining_ms - tick, start_ms, context)
    end
  end
end
