defmodule ClaudeCode.CostHook do
  @moduledoc """
  Session-exit cost summary and persistence.

  Ported from: src/costHook.ts

  In TypeScript, `useCostSummary` is a React hook that registers a `process.on('exit')`
  listener to:
  1. Print the total cost to stdout (when the user has Console billing access).
  2. Call `saveCurrentSessionCosts/1` to persist cost and FPS metrics to the
     project config for the next session's analytics.

  In Elixir, there is no React lifecycle, but the same two responsibilities
  are handled here. `on_session_exit/1` is called by `ClaudeCode.Application`
  during graceful shutdown (or by the CLI entrypoint after the REPL exits).

  ## Usage

      # Register the cost summary to be printed at process exit.
      ClaudeCode.CostHook.register()

      # Or call directly when you know the session has ended:
      ClaudeCode.CostHook.on_session_exit()
  """

  alias ClaudeCode.CostTracker

  @doc """
  Registers an `:init.stop` callback (via `:erlang.on_halt/1`) so the cost
  summary is printed and persisted automatically when the VM exits.

  Should be called once at CLI startup. Safe to call multiple times (idempotent
  via process dictionary guard).
  """
  @spec register() :: :ok
  def register do
    # Guard against double-registration in the same process.
    unless Process.get(:cost_hook_registered) do
      Process.put(:cost_hook_registered, true)
      # Schedule on_session_exit to run when the current process exits.
      # For the CLI escript entrypoint process, this fires after the REPL loop
      # returns, before the VM halts.
      Process.flag(:trap_exit, true)
      spawn_link(fn ->
        receive do
          {:EXIT, _, _} -> on_session_exit()
        end
      end)
    end

    :ok
  end

  @doc """
  Prints the total cost summary (when billing access is available) and
  persists session cost metrics to the project config.

  Mirrors the `process.on('exit', f)` handler body in `src/costHook.ts`.
  """
  @spec on_session_exit() :: :ok
  def on_session_exit do
    on_session_exit(nil)
  end

  @doc """
  Same as `on_session_exit/0` but accepts an optional FPS metrics map.

  ## FPS metrics format

      %{
        average: float(),        # mean frames-per-second over the session
        low_1_pct: float()       # 1st-percentile FPS (jank indicator)
      }
  """
  @spec on_session_exit(map() | nil) :: :ok
  def on_session_exit(fps_metrics) do
    if has_console_billing_access?() do
      summary = CostTracker.format_total_cost()

      if summary != "" do
        IO.puts("\n#{summary}")
      end
    end

    CostTracker.save_current_session_costs(fps_metrics)
    :ok
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Delegates to ClaudeCode.Utils.Billing when available; defaults to false
  # so the cost summary is silently omitted on builds without billing support.
  defp has_console_billing_access? do
    if Code.ensure_loaded?(ClaudeCode.Utils.Billing) do
      try do
        apply(ClaudeCode.Utils.Billing, :has_console_billing_access?, [])
      rescue
        _ -> false
      end
    else
      false
    end
  end
end
