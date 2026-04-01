defmodule ClaudeCode.Utils.ComputerUse.DrainRunLoop do
  @moduledoc """
  Conceptual port of the macOS CFRunLoop pump used by the Swift computer-use
  native module.

  Ported from: src/utils/computerUse/drainRunLoop.ts

  ## Background (macOS-specific)

  Swift's four `@MainActor` async methods (`captureExcluding`, `captureRegion`,
  `apps.listInstalled`, `resolvePrepareCapture`) and the input library's
  `key()`/`keys()` all dispatch to `DispatchQueue.main`. Under libuv (Node/Bun)
  that queue never drains — the promises hang. Electron drains it via
  `CFRunLoop`; this module provides an equivalent drain pump for the CLI.

  ## Elixir port

  In Erlang/Elixir there is no CFRunLoop: all Elixir code already runs in a
  concurrent, preemptive scheduler. The native binding (if any) is wrapped in
  a `Task` and the timeout logic mirrors the original.

  This module provides `drain_run_loop/2` — execute an async function with a
  30-second deadline — and `retain_pump/0` / `release_pump/0` for callers
  (like `EscHotkey`) that hold a long-lived pump reference.

  The actual Swift `_drainMainRunLoop` call is only meaningful when running on
  macOS with the NAPI native module. Elixir code that calls into the native
  binding via `ClaudeCode.Utils.ComputerUse.Executor` is responsible for
  spawning the native call in a Task; `drain_run_loop/2` here wraps that with
  a timeout.
  """

  require Logger

  @timeout_ms 30_000

  # ETS table storing the refcount
  @table :claude_cu_drain_run_loop
  @count_key :pump_count

  # ---------------------------------------------------------------------------
  # Pump refcount (for EscHotkey)
  # ---------------------------------------------------------------------------

  @doc """
  Increment the pump retain count. If this is the first retain, the pump is
  "started" (no-op in Elixir; meaningful in the Node/macOS original).
  """
  @spec retain_pump() :: :ok
  def retain_pump do
    ensure_table()
    prev = :ets.update_counter(@table, @count_key, {2, 1}, {@count_key, 0})
    if prev == 0 do
      Logger.debug("[DrainRunLoop] pump started")
    end
    :ok
  end

  @doc """
  Decrement the pump retain count. When it reaches zero the pump is "stopped".
  """
  @spec release_pump() :: :ok
  def release_pump do
    ensure_table()
    new = :ets.update_counter(@table, @count_key, {2, -1, 0, 0}, {@count_key, 0})
    if new <= 0 do
      Logger.debug("[DrainRunLoop] pump stopped")
    end
    :ok
  end

  # ---------------------------------------------------------------------------
  # Timed execution
  # ---------------------------------------------------------------------------

  @doc """
  Execute `fun/0` (which must return a value or raise) with a #{@timeout_ms}ms
  deadline. Holds a pump retain reference for the duration.

  Returns `{:ok, result}` or `{:error, :timeout | reason}`.
  """
  @spec drain_run_loop((() -> term()), timeout()) :: {:ok, term()} | {:error, term()}
  def drain_run_loop(fun, timeout \\ @timeout_ms) when is_function(fun, 0) do
    retain_pump()

    task = Task.async(fn ->
      try do
        {:ok, fun.()}
      rescue
        e -> {:error, Exception.message(e)}
      end
    end)

    result =
      case Task.yield(task, timeout) do
        {:ok, value} -> value
        nil ->
          Task.shutdown(task, :brutal_kill)
          {:error, :timeout}
      end

    release_pump()
    result
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:set, :public, :named_table])
        :ets.insert(@table, {@count_key, 0})
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
