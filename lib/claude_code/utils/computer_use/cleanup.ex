defmodule ClaudeCode.Utils.ComputerUse.Cleanup do
  @moduledoc """
  Turn-end cleanup for the computer-use MCP surface.

  Ported from: src/utils/computerUse/cleanup.ts

  ## Responsibilities

    1. **Auto-unhide** apps that `prepareForAction` hid during the turn.
       A 5-second timeout prevents a hang on abort paths.
    2. **Unregister** the Escape hotkey tap (before lock release, idempotent).
    3. **Release** the file-based computer-use lock. Sends an OS notification
       when the lock is actually released.

  ## Call sites

  This is called from three sites in the query pipeline:
    * Natural turn end
    * Abort during streaming
    * Abort during tool execution

  All three gate on `feature(:chicago_mcp)`. Non-CU turns exit immediately via
  the `is_lock_held_locally?` check (zero-syscall).
  """

  require Logger

  alias ClaudeCode.Utils.ComputerUse.ComputerUseLock
  alias ClaudeCode.Utils.ComputerUse.EscHotkey

  @unhide_timeout_ms 5_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Perform all turn-end computer-use cleanup for the given `session_id`.

  `ctx` may optionally contain:
    * `:hidden_during_turn` — a list of bundle IDs to unhide
    * `:send_os_notification` — a 1-arity callback `(map() -> :ok)` for notifications
    * `:set_app_state` — a 1-arity callback to clear `hidden_during_turn` state

  No-ops cheaply when the lock is not held locally.
  """
  @spec cleanup_after_turn(String.t(), map()) :: :ok
  def cleanup_after_turn(session_id, ctx \\ %{}) do
    # Zero-syscall pre-check: skip entirely on non-CU turns
    unless ComputerUseLock.is_lock_held_locally?() do
      :ok
    else
      do_cleanup(session_id, ctx)
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp do_cleanup(session_id, ctx) do
    # Step 1 — unhide apps that were hidden during the turn
    hidden = Map.get(ctx, :hidden_during_turn, [])

    unless Enum.empty?(hidden) do
      unhide_task = Task.async(fn -> unhide_apps(hidden, ctx) end)

      case Task.yield(unhide_task, @unhide_timeout_ms) do
        {:ok, _} ->
          :ok

        nil ->
          Task.shutdown(unhide_task, :brutal_kill)

          Logger.warning(
            "[ComputerUse] auto-unhide timed out after #{@unhide_timeout_ms}ms"
          )
      end

      # Clear hidden_during_turn state via callback if provided
      if set_app_state = Map.get(ctx, :set_app_state) do
        set_app_state.(%{hidden_during_turn: nil})
      end
    end

    # Step 2 — unregister ESC hotkey (idempotent) before lock release
    try do
      EscHotkey.unregister_esc_hotkey()
    rescue
      e ->
        Logger.warning("[ComputerUse] unregisterEscHotkey failed: #{Exception.message(e)}")
    end

    # Step 3 — release the lock; notify on success
    if ComputerUseLock.release(session_id) do
      notify = Map.get(ctx, :send_os_notification)

      if notify do
        notify.(%{
          message: "Claude is done using your computer",
          notification_type: :computer_use_exit
        })
      end
    end

    :ok
  end

  defp unhide_apps(bundle_ids, _ctx) do
    # In the full implementation, this would call the executor's `unhide_apps/1`
    # native binding. Here we log and continue — the executor module handles
    # the actual platform call.
    Logger.debug("[ComputerUse] auto-unhide: #{inspect(bundle_ids)}")

    try do
      executor = ClaudeCode.Utils.ComputerUse.Executor

      if function_exported?(executor, :unhide_apps, 1) do
        executor.unhide_apps(bundle_ids)
      end
    rescue
      e ->
        Logger.warning("[ComputerUse] auto-unhide failed: #{Exception.message(e)}")
    end
  end
end
