defmodule ClaudeCode.Context.Mailbox do
  @moduledoc """
  Mailbox context — a simple message queue shared across a session.

  In the TypeScript source, `Mailbox` is a class with `send` / `receive`
  semantics provided via React context.  Here the mailbox is a named
  `GenServer` process started by the supervision tree; callers interact
  with it through the public API.

  A mailbox holds a queue of arbitrary Elixir terms.  Producers call
  `send_message/2` and consumers call `receive_message/1` (non-blocking)
  or subscribe with `subscribe/1` to be notified when a message arrives.

  Ported from: src/context/mailbox.tsx
  """

  use GenServer
  require Logger

  @type message :: term()

  # ── Client API ──────────────────────────────────────────────────────────

  @doc """
  Enqueues `message` in the mailbox.
  """
  @spec send_message(GenServer.server(), message()) :: :ok
  def send_message(server \\ __MODULE__, message) do
    GenServer.cast(server, {:send, message})
  end

  @doc """
  Dequeues and returns the oldest message, or `{:error, :empty}` when the
  queue is empty.
  """
  @spec receive_message(GenServer.server()) :: {:ok, message()} | {:error, :empty}
  def receive_message(server \\ __MODULE__) do
    GenServer.call(server, :receive)
  end

  @doc """
  Subscribes the calling process to mailbox notifications.

  The subscriber receives `{:mailbox_message, message}` whenever a message
  is enqueued.
  """
  @spec subscribe(GenServer.server()) :: :ok
  def subscribe(server \\ __MODULE__) do
    GenServer.call(server, {:subscribe, self()})
  end

  @doc """
  Unsubscribes the calling process from mailbox notifications.
  """
  @spec unsubscribe(GenServer.server()) :: :ok
  def unsubscribe(server \\ __MODULE__) do
    GenServer.call(server, {:unsubscribe, self()})
  end

  @doc """
  Returns the current queue depth (number of pending messages).
  """
  @spec size(GenServer.server()) :: non_neg_integer()
  def size(server \\ __MODULE__) do
    GenServer.call(server, :size)
  end

  # ── GenServer lifecycle ─────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, :ok, name: name)
  end

  @impl true
  def init(:ok) do
    {:ok, %{queue: :queue.new(), subscribers: MapSet.new()}}
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────

  @impl true
  def handle_cast({:send, message}, state) do
    notify_subscribers(state.subscribers, message)
    {:noreply, %{state | queue: :queue.in(message, state.queue)}}
  end

  @impl true
  def handle_call(:receive, _from, state) do
    case :queue.out(state.queue) do
      {{:value, message}, new_queue} ->
        {:reply, {:ok, message}, %{state | queue: new_queue}}

      {:empty, _} ->
        {:reply, {:error, :empty}, state}
    end
  end

  @impl true
  def handle_call({:subscribe, pid}, _from, state) do
    Process.monitor(pid)
    {:reply, :ok, %{state | subscribers: MapSet.put(state.subscribers, pid)}}
  end

  @impl true
  def handle_call({:unsubscribe, pid}, _from, state) do
    {:reply, :ok, %{state | subscribers: MapSet.delete(state.subscribers, pid)}}
  end

  @impl true
  def handle_call(:size, _from, state) do
    {:reply, :queue.len(state.queue), state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, %{state | subscribers: MapSet.delete(state.subscribers, pid)}}
  end

  # ── Private helpers ─────────────────────────────────────────────────────

  defp notify_subscribers(subscribers, message) do
    for pid <- subscribers do
      send(pid, {:mailbox_message, message})
    end
  end
end
