defmodule ClaudeCode.Bridge.ReplBridgeHandle do
  @moduledoc """
  Global pointer to the active REPL bridge handle.

  Ported from: src/bridge/replBridgeHandle.ts

  Allows callers outside the bridge process tree (tools, slash commands) to
  invoke handle methods. Same one-bridge-per-process justification as
  `BridgeDebug` — the handle's closure captures the session ID and
  `get_access_token` that created the session.

  Set from the REPL bridge when init completes; cleared on teardown.
  """

  use Agent

  @doc "Start the handle registry agent."
  def start_link(_opts \\ []) do
    Agent.start_link(fn -> nil end, name: __MODULE__)
  end

  @doc """
  Set the active REPL bridge handle.

  Also publishes (or clears) the bridge session ID in the session record so
  other local peers can de-dup it from their bridge list.
  """
  @spec set_handle(map() | nil) :: :ok
  def set_handle(handle) do
    Agent.update(__MODULE__, fn _state -> handle end)

    # Publish (or clear) our bridge session ID in the session record.
    compat_id = get_self_bridge_compat_id()

    Task.start(fn ->
      ClaudeCode.ConcurrentSessions.update_session_bridge_id(compat_id)
    end)

    :ok
  end

  @doc "Return the active REPL bridge handle, or `nil` if none is registered."
  @spec get_handle() :: map() | nil
  def get_handle do
    Agent.get(__MODULE__, & &1)
  end

  @doc """
  Return our own bridge session ID in the `session_*` compat format, or
  `nil` if the bridge isn't connected.
  """
  @spec get_self_bridge_compat_id() :: String.t() | nil
  def get_self_bridge_compat_id do
    case get_handle() do
      nil ->
        nil

      handle ->
        session_id = handle[:bridge_session_id] || handle["bridge_session_id"]

        if session_id do
          ClaudeCode.Bridge.SessionIdCompat.to_compat_session_id(session_id)
        end
    end
  end
end
