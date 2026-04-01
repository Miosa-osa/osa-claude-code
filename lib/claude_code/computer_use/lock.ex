defmodule ClaudeCode.ComputerUse.Lock do
  @moduledoc """
  Computer-use session locking via GenServer + Registry.

  Only one session may control the computer at a time. This prevents two
  concurrent agents from sending conflicting mouse/keyboard events.

  ## Why NOT file-based PID locks (fixing the TypeScript TOCTOU)

  The TypeScript source (`computerUseLock.ts`) uses a file-based lock with
  `O_EXCL` (`writeFile flag: 'wx'`) and PID liveness checks. This approach
  has a TOCTOU (time-of-check / time-of-use) race condition:

  1. Process A reads the lock file and finds the owning PID is dead → "stale"
  2. Process B reads the lock file and also concludes it's stale
  3. Both A and B call `unlink` and then `O_EXCL writeFile`
  4. The OS guarantees only one create succeeds — but between the `unlink`
     and the new `writeFile`, there is a window where neither process holds
     the lock, and a third process could enter.

  The BEAM process model gives us a better primitive: a named GenServer
  registered in a local Registry. The lock is held as long as the owning
  GenServer process is alive. Acquisition is a single `:gen_server.call/3`,
  which is an atomic message-pass-and-reply — no filesystem, no race.

  ## Reentrant acquisition

  A session that already holds the lock can call `try_acquire/1` again and
  will receive `{:acquired, :reentrant}` rather than being blocked. This
  mirrors the TypeScript behaviour.

  ## Automatic release on crash

  Because the lock is held by a GenServer process, it is automatically
  released if the owning process crashes — no stale locks ever.
  """

  use GenServer

  require Logger

  @registry ClaudeCode.ComputerUse.LockRegistry
  @server_name __MODULE__

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type acquire_result ::
          {:acquired, :fresh}
          | {:acquired, :reentrant}
          | {:blocked, String.t()}

  @type check_result ::
          :free
          | :held_by_self
          | {:blocked, String.t()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Start the lock server under a supervisor."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @server_name)
  end

  @doc """
  Try to acquire the computer-use lock for `session_id`.

  Returns:
  - `{:acquired, :fresh}` — first acquisition, caller should fire enter-notification
  - `{:acquired, :reentrant}` — same session already holds the lock
  - `{:blocked, by_session_id}` — another session holds the lock
  """
  @spec try_acquire(String.t()) :: acquire_result()
  def try_acquire(session_id) do
    GenServer.call(@server_name, {:try_acquire, session_id})
  end

  @doc """
  Check lock state without acquiring. Used by `request_access` and
  `list_granted_applications` which must inspect the lock without taking it.

  Returns `:free`, `:held_by_self`, or `{:blocked, by_session_id}`.
  """
  @spec check(String.t()) :: check_result()
  def check(session_id) do
    GenServer.call(@server_name, {:check, session_id})
  end

  @doc """
  Release the computer-use lock if `session_id` owns it.

  Returns `:released` if we released it, `:not_held` otherwise.
  Idempotent — calling release when not holding the lock is safe.
  """
  @spec release(String.t()) :: :released | :not_held
  def release(session_id) do
    GenServer.call(@server_name, {:release, session_id})
  end

  @doc "Returns true if any session currently holds the lock."
  @spec locked?() :: boolean()
  def locked? do
    GenServer.call(@server_name, :locked?)
  end

  # ---------------------------------------------------------------------------
  # GenServer state and callbacks
  # ---------------------------------------------------------------------------

  defstruct [:holder_session_id, :holder_pid, :acquired_at]

  @impl GenServer
  def init(_opts) do
    {:ok, %__MODULE__{}}
  end

  @impl GenServer
  def handle_call({:try_acquire, session_id}, {caller_pid, _}, state) do
    cond do
      # No current holder — acquire fresh
      is_nil(state.holder_session_id) ->
        monitor_ref = Process.monitor(caller_pid)
        new_state = %__MODULE__{
          holder_session_id: session_id,
          holder_pid: {caller_pid, monitor_ref},
          acquired_at: System.system_time(:millisecond)
        }

        Logger.debug("[cu:lock] Acquired fresh by session=#{session_id} pid=#{inspect(caller_pid)}")
        {:reply, {:acquired, :fresh}, new_state}

      # Same session — reentrant
      state.holder_session_id == session_id ->
        Logger.debug("[cu:lock] Reentrant acquire by session=#{session_id}")
        {:reply, {:acquired, :reentrant}, state}

      # Different session — check if holder is still alive
      true ->
        {holder_pid, _ref} = state.holder_pid

        if Process.alive?(holder_pid) do
          Logger.debug(
            "[cu:lock] Blocked: session=#{session_id} by holder=#{state.holder_session_id}"
          )

          {:reply, {:blocked, state.holder_session_id}, state}
        else
          # Holder process is dead — recover the lock
          Logger.warning(
            "[cu:lock] Recovering stale lock from dead session=#{state.holder_session_id}"
          )

          monitor_ref = Process.monitor(caller_pid)
          new_state = %__MODULE__{
            holder_session_id: session_id,
            holder_pid: {caller_pid, monitor_ref},
            acquired_at: System.system_time(:millisecond)
          }

          {:reply, {:acquired, :fresh}, new_state}
        end
    end
  end

  @impl GenServer
  def handle_call({:check, session_id}, _from, state) do
    result =
      cond do
        is_nil(state.holder_session_id) -> :free
        state.holder_session_id == session_id -> :held_by_self
        true ->
          {holder_pid, _} = state.holder_pid

          if Process.alive?(holder_pid) do
            {:blocked, state.holder_session_id}
          else
            :free
          end
      end

    {:reply, result, state}
  end

  @impl GenServer
  def handle_call({:release, session_id}, _from, state) do
    if state.holder_session_id == session_id do
      # Stop monitoring the holder process
      case state.holder_pid do
        {_pid, ref} -> Process.demonitor(ref, [:flush])
        _ -> :ok
      end

      Logger.debug("[cu:lock] Released by session=#{session_id}")
      {:reply, :released, %__MODULE__{}}
    else
      {:reply, :not_held, state}
    end
  end

  @impl GenServer
  def handle_call(:locked?, _from, state) do
    is_held = not is_nil(state.holder_session_id) and
      case state.holder_pid do
        {pid, _} -> Process.alive?(pid)
        _ -> false
      end

    {:reply, is_held, state}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, _pid, reason}, state) do
    # The holder process died — release the lock automatically
    Logger.warning(
      "[cu:lock] Holder process died (reason=#{inspect(reason)}), releasing lock for session=#{state.holder_session_id}"
    )

    {:noreply, %__MODULE__{}}
  end
end
