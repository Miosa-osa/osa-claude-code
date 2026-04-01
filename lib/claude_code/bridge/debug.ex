defmodule ClaudeCode.Bridge.Debug do
  @moduledoc """
  Ant-only fault injection and debug handle for bridge recovery paths.

  Ported from: src/bridge/bridgeDebug.ts

  Provides a `BridgeDebugHandle` that can:
  - Fire the transport's permanent-close handler directly
  - Force a reconnect
  - Queue one-shot faults for the next N calls to named API methods
  - Abort the at-capacity sleep so an injected poll fault lands immediately

  Module-level state is intentional: one bridge per REPL process, and the
  `/bridge-kick` slash command has no other way to reach into the bridge
  core's closures. `clear/0` resets both the handle and the fault queue.

  Only used when `USER_TYPE=ant`. Zero overhead in external builds because
  callers guard calls with `if ant_user?/0`.
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type fault_method :: :poll_for_work | :register_environment | :reconnect_session | :heartbeat_work

  @type fault_kind :: :fatal | :transient

  @type bridge_fault :: %{
          required(:method) => fault_method(),
          required(:kind) => fault_kind(),
          required(:status) => non_neg_integer(),
          optional(:error_type) => String.t(),
          required(:count) => pos_integer()
        }

  @type debug_handle :: %{
          required(:fire_close) => (non_neg_integer() -> any()),
          required(:force_reconnect) => (() -> any()),
          required(:inject_fault) => (bridge_fault() -> any()),
          required(:wake_poll_loop) => (() -> any()),
          required(:describe) => (() -> String.t())
        }

  # ---------------------------------------------------------------------------
  # Module-level agent state (one bridge per process)
  # ---------------------------------------------------------------------------

  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{handle: nil, fault_queue: []} end, name: __MODULE__)
  end

  @doc "Register the active bridge's debug handle."
  @spec register_handle(debug_handle()) :: :ok
  def register_handle(handle) do
    Agent.update(__MODULE__, fn state -> %{state | handle: handle} end)
  end

  @doc "Clear the debug handle and fault queue (called on bridge teardown)."
  @spec clear() :: :ok
  def clear do
    Agent.update(__MODULE__, fn _state -> %{handle: nil, fault_queue: []} end)
  end

  @doc "Return the active debug handle, or `nil` if none is registered."
  @spec get_handle() :: debug_handle() | nil
  def get_handle do
    Agent.get(__MODULE__, & &1.handle)
  end

  @doc """
  Queue a fault for the next `fault.count` calls to `fault.method`.
  Only operative when `USER_TYPE=ant`.
  """
  @spec inject_fault(bridge_fault()) :: :ok
  def inject_fault(fault) do
    Logger.debug(
      "[bridge:debug] Queued fault: #{fault.method} #{fault.kind}/#{fault.status}" <>
        "#{if fault[:error_type], do: "/#{fault.error_type}", else: ""} ×#{fault.count}"
    )

    Agent.update(__MODULE__, fn state ->
      %{state | fault_queue: state.fault_queue ++ [fault]}
    end)
  end

  @doc """
  Consume a queued fault for `method`, if one exists.

  Returns `{:fault, fault}` and decrements (or removes) the entry, or
  `:no_fault` when no matching entry is present.
  """
  @spec consume_fault(fault_method()) :: {:fault, bridge_fault()} | :no_fault
  def consume_fault(method) do
    Agent.get_and_update(__MODULE__, fn state ->
      case Enum.find_index(state.fault_queue, &(&1.method == method)) do
        nil ->
          {:no_fault, state}

        idx ->
          fault = Enum.at(state.fault_queue, idx)
          updated_fault = %{fault | count: fault.count - 1}

          new_queue =
            if updated_fault.count <= 0 do
              List.delete_at(state.fault_queue, idx)
            else
              List.replace_at(state.fault_queue, idx, updated_fault)
            end

          {{:fault, fault}, %{state | fault_queue: new_queue}}
      end
    end)
  end

  @doc """
  Returns `true` when the process is running as an Anthropic-internal user
  (i.e. `USER_TYPE=ant`). Used as a guard before calling any ant-only path.
  """
  @spec ant_user?() :: boolean()
  def ant_user?, do: System.get_env("USER_TYPE") == "ant"
end
