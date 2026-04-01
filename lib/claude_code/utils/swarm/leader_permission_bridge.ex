defmodule ClaudeCode.Utils.Swarm.LeaderPermissionBridge do
  @moduledoc """
  Module-level bridge for the leader's tool-use confirm queue and permission
  context setter.

  Ported from: src/utils/swarm/leaderPermissionBridge.ts

  ## Purpose

  In the TypeScript source, in-process teammates trigger the standard
  `ToolUseConfirm` dialog in the leader's REPL rather than the worker
  permission badge.  Two module-level references are registered:

  1. `setToolUseConfirmQueue` — appends a confirm dialog item to the UI queue.
  2. `setToolPermissionContext` — updates the permission context after the user
     grants "always allow" access.

  In Elixir, there is no React REPL.  The bridge uses an ETS table to store
  callback functions (represented as pids / GenServer refs) that can be
  invoked when an in-process teammate needs leader-side permission handling.

  ## Usage

  The agent server acting as leader calls `register_confirm_queue_fn/1` to
  register a callback during session setup, and `unregister_confirm_queue_fn/0`
  on shutdown.  In-process teammate permission paths call
  `get_confirm_queue_fn/0` to retrieve the callback before invoking it.
  """

  @ets_table :claude_leader_permission_bridge

  # ── Registration ─────────────────────────────────────────────────────────

  @doc "Register the leader's tool-use confirm-queue callback."
  @spec register_confirm_queue_fn(function()) :: :ok
  def register_confirm_queue_fn(fun) when is_function(fun) do
    ensure_table()
    :ets.insert(@ets_table, {:confirm_queue_fn, fun})
    :ok
  end

  @doc "Unregister the leader's tool-use confirm-queue callback."
  @spec unregister_confirm_queue_fn() :: :ok
  def unregister_confirm_queue_fn do
    ensure_table()
    :ets.delete(@ets_table, :confirm_queue_fn)
    :ok
  end

  @doc "Retrieve the registered confirm-queue function, or nil if not set."
  @spec get_confirm_queue_fn() :: function() | nil
  def get_confirm_queue_fn do
    ensure_table()

    case :ets.lookup(@ets_table, :confirm_queue_fn) do
      [{_, fun}] -> fun
      [] -> nil
    end
  end

  @doc "Register the leader's tool-permission-context setter."
  @spec register_permission_context_fn(function()) :: :ok
  def register_permission_context_fn(fun) when is_function(fun) do
    ensure_table()
    :ets.insert(@ets_table, {:permission_context_fn, fun})
    :ok
  end

  @doc "Unregister the leader's tool-permission-context setter."
  @spec unregister_permission_context_fn() :: :ok
  def unregister_permission_context_fn do
    ensure_table()
    :ets.delete(@ets_table, :permission_context_fn)
    :ok
  end

  @doc "Retrieve the registered permission-context setter, or nil if not set."
  @spec get_permission_context_fn() :: function() | nil
  def get_permission_context_fn do
    ensure_table()

    case :ets.lookup(@ets_table, :permission_context_fn) do
      [{_, fun}] -> fun
      [] -> nil
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
