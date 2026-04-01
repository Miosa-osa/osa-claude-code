defmodule ClaudeCode.Bridge.CapacityWake do
  @moduledoc """
  Shared capacity-wake primitive for bridge poll loops.

  Ported from: src/bridge/capacityWake.ts

  Both the REPL bridge and the standalone bridge need to sleep while "at
  capacity" but wake early when either:
  - (a) the outer loop signal fires (shutdown), or
  - (b) capacity frees up (session done / transport lost).

  This module encapsulates a wake controller that can be used with
  `Process.sleep/1` alternatives or a receive-based wait pattern.

  ## Usage

      {:ok, wake} = CapacityWake.new()
      # In the poll loop:
      CapacityWake.sleep_until_wake_or_timeout(wake, 600_000)
      # When capacity frees up (from another process):
      CapacityWake.wake(wake)

  The wake handle is a small struct wrapping a PID. All state lives in a
  lightweight GenServer so it can be called from any process.
  """

  use GenServer

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type t :: %__MODULE__{pid: pid()}

  defstruct pid: nil

  # ---------------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------------

  @doc "Create a new capacity-wake controller."
  @spec new() :: {:ok, t()}
  def new do
    {:ok, pid} = GenServer.start_link(__MODULE__, [])
    {:ok, %__MODULE__{pid: pid}}
  end

  @doc """
  Sleep for up to `timeout_ms` milliseconds, waking early if `wake/1` is
  called or the process receives a shutdown signal.

  Returns `:woken` if woken early, `:timeout` on natural expiry.
  """
  @spec sleep_until_wake_or_timeout(t(), non_neg_integer()) :: :woken | :timeout
  def sleep_until_wake_or_timeout(%__MODULE__{pid: pid}, timeout_ms) do
    GenServer.call(pid, {:wait, timeout_ms}, timeout_ms + 5_000)
  end

  @doc """
  Abort the current at-capacity sleep and arm a fresh controller so the
  poll loop immediately re-checks for new work.
  """
  @spec wake(t()) :: :ok
  def wake(%__MODULE__{pid: pid}) do
    GenServer.cast(pid, :wake)
  end

  @doc "Stop the controller process."
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{pid: pid}) do
    GenServer.stop(pid, :normal)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init([]) do
    {:ok, %{waiter: nil, timer: nil}}
  end

  @impl GenServer
  def handle_call({:wait, timeout_ms}, from, state) do
    timer = Process.send_after(self(), {:timeout, from}, timeout_ms)
    {:noreply, %{state | waiter: from, timer: timer}}
  end

  @impl GenServer
  def handle_cast(:wake, %{waiter: nil} = state) do
    # No one is waiting — just reset for next call
    {:noreply, state}
  end

  @impl GenServer
  def handle_cast(:wake, %{waiter: waiter, timer: timer} = state) do
    if timer, do: Process.cancel_timer(timer)
    GenServer.reply(waiter, :woken)
    {:noreply, %{state | waiter: nil, timer: nil}}
  end

  @impl GenServer
  def handle_info({:timeout, from}, state) do
    GenServer.reply(from, :timeout)
    {:noreply, %{state | waiter: nil, timer: nil}}
  end
end
