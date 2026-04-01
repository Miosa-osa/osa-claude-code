defmodule ClaudeCode.Utils.Signal do
  @moduledoc """
  Tiny listener-set primitive for pure event signals (no stored state).

  Ported from: src/utils/signal.ts

  ## Overview

  Provides an in-process pub/sub signal where listeners are notified when
  `emit/2` is called with event arguments.  Unlike stores, there is no snapshot
  or current value — subscribers are only told "something happened".

  In Elixir this is implemented as a lightweight `GenServer` that holds a set
  of subscriber PIDs.  Emitting a signal sends a `{:signal, signal_id, args}`
  message to every registered process.

  ## Usage

      # Create a signal (returns a unique reference)
      {:ok, pid} = ClaudeCode.Utils.Signal.start_link()

      # Subscribe
      unsub = ClaudeCode.Utils.Signal.subscribe(pid, self())

      # Emit (broadcasts to all subscribers)
      ClaudeCode.Utils.Signal.emit(pid, [:settings_changed, "userSettings"])

      # Receive
      receive do
        {:signal, ^pid, args} -> IO.inspect(args)
      end

      # Unsubscribe
      unsub.()

  ## Key Functions

    * `start_link/1` — Starts a signal process.
    * `subscribe/2` — Registers a subscriber PID; returns an unsubscribe fn.
    * `emit/2` — Notifies all subscribers.
    * `clear/1` — Removes all subscribers.
  """

  use GenServer

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Starts a signal process."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, opts)
  end

  @doc """
  Subscribes `subscriber_pid` to the signal identified by `signal_pid`.

  Returns a zero-arity unsubscribe function.

  When the subscribed signal emits, the subscriber receives:
  `{:signal, signal_pid, args}` where `args` is the list passed to `emit/2`.
  """
  @spec subscribe(pid(), pid()) :: (() -> :ok)
  def subscribe(signal_pid, subscriber_pid) when is_pid(signal_pid) and is_pid(subscriber_pid) do
    ref = make_ref()
    GenServer.call(signal_pid, {:subscribe, subscriber_pid, ref})

    fn ->
      GenServer.cast(signal_pid, {:unsubscribe, ref})
      :ok
    end
  end

  @doc """
  Emits the signal, sending `{:signal, signal_pid, args}` to all subscribers.

  `args` defaults to `[]` when omitted.
  """
  @spec emit(pid(), [any()]) :: :ok
  def emit(signal_pid, args \\ []) when is_pid(signal_pid) and is_list(args) do
    GenServer.cast(signal_pid, {:emit, args})
  end

  @doc "Removes all subscribers."
  @spec clear(pid()) :: :ok
  def clear(signal_pid) when is_pid(signal_pid) do
    GenServer.cast(signal_pid, :clear)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  # State: %{ref => subscriber_pid}
  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:subscribe, pid, ref}, _from, state) do
    {:reply, :ok, Map.put(state, ref, pid)}
  end

  @impl true
  def handle_cast({:unsubscribe, ref}, state) do
    {:noreply, Map.delete(state, ref)}
  end

  @impl true
  def handle_cast({:emit, args}, state) do
    self_pid = self()

    Enum.each(state, fn {_ref, pid} ->
      if Process.alive?(pid) do
        send(pid, {:signal, self_pid, args})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_cast(:clear, _state) do
    {:noreply, %{}}
  end
end
