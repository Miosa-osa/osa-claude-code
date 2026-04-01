defmodule ClaudeCode.Context.Notifications do
  @moduledoc """
  Notification queue context.

  Manages a prioritised notification queue with:
  - Priority levels: `:low | :medium | :high | :immediate`
  - Per-key deduplication and folding (merge notifications with the same key)
  - Invalidation (remove existing notifications by key when a new one arrives)
  - Timed auto-dismiss (default 8 000 ms)

  In the TypeScript source, this lives as a React hook that mutates `AppState`.
  Here it is a `GenServer` so notification state can be observed from outside
  the UI layer.

  Ported from: src/context/notifications.tsx
  """

  use GenServer
  require Logger

  @default_timeout_ms 8_000

  # ── Types ───────────────────────────────────────────────────────────────

  @type priority :: :low | :medium | :high | :immediate

  @type notification :: %{
          key: String.t(),
          priority: priority(),
          text: String.t(),
          timeout_ms: non_neg_integer() | nil,
          invalidates: [String.t()] | nil,
          fold: ((map(), map()) -> map()) | nil
        }

  @type state :: %{
          current: notification() | nil,
          queue: [notification()],
          current_timer: reference() | nil,
          subscribers: MapSet.t(pid())
        }

  # ── Client API ──────────────────────────────────────────────────────────

  @doc """
  Adds `notification` to the notification queue.

  `:immediate` priority notifications bypass the queue and display right away,
  preempting the current notification if one is active.
  """
  @spec add_notification(GenServer.server(), notification()) :: :ok
  def add_notification(server \\ __MODULE__, notification) do
    GenServer.cast(server, {:add_notification, notification})
  end

  @doc """
  Removes the notification with the given key from both the current slot and
  the queue.
  """
  @spec remove_notification(GenServer.server(), String.t()) :: :ok
  def remove_notification(server \\ __MODULE__, key) do
    GenServer.cast(server, {:remove_notification, key})
  end

  @doc """
  Returns the current notification state.
  """
  @spec get_state(GenServer.server()) :: state()
  def get_state(server \\ __MODULE__) do
    GenServer.call(server, :get_state)
  end

  @doc """
  Subscribes the calling process to notification state changes.

  The subscriber receives `{:notification_state_changed, state()}` after every
  mutation.
  """
  @spec subscribe(GenServer.server()) :: :ok
  def subscribe(server \\ __MODULE__) do
    GenServer.call(server, {:subscribe, self()})
  end

  @doc """
  Unsubscribes the calling process.
  """
  @spec unsubscribe(GenServer.server()) :: :ok
  def unsubscribe(server \\ __MODULE__) do
    GenServer.call(server, {:unsubscribe, self()})
  end

  # ── GenServer lifecycle ─────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, :ok, name: name)
  end

  @impl true
  def init(:ok) do
    state = %{
      current: nil,
      queue: [],
      current_timer: nil,
      subscribers: MapSet.new()
    }

    {:ok, state}
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, state, state}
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
  def handle_cast({:add_notification, notif}, state) do
    new_state = do_add_notification(notif, state)
    {:noreply, broadcast(new_state)}
  end

  @impl true
  def handle_cast({:remove_notification, key}, state) do
    new_state = do_remove_notification(key, state)
    {:noreply, broadcast(new_state)}
  end

  @impl true
  def handle_info({:dismiss, key}, state) do
    if state.current && state.current.key == key do
      new_state = %{state | current: nil, current_timer: nil}
      {:noreply, broadcast(process_queue(new_state))}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, %{state | subscribers: MapSet.delete(state.subscribers, pid)}}
  end

  # ── Private: add logic ──────────────────────────────────────────────────

  defp do_add_notification(%{priority: :immediate} = notif, state) do
    cancel_timer(state.current_timer)

    new_queue =
      state.queue
      |> maybe_requeue_current(state.current)
      |> Enum.reject(&(&1.priority == :immediate))
      |> invalidate(notif)

    timer = schedule_dismiss(notif)

    %{state | current: notif, queue: new_queue, current_timer: timer}
  end

  defp do_add_notification(notif, state) do
    # Try folding into current
    if notif.fold && state.current && state.current.key == notif.key do
      folded = notif.fold.(state.current, notif)
      cancel_timer(state.current_timer)
      timer = schedule_dismiss(folded)
      process_queue(%{state | current: folded, current_timer: timer})
    else
      # Try folding into queue
      queue_idx = Enum.find_index(state.queue, &(&1.key == notif.key))

      cond do
        notif.fold && queue_idx != nil ->
          folded = notif.fold.(Enum.at(state.queue, queue_idx), notif)
          new_queue = List.replace_at(state.queue, queue_idx, folded)
          process_queue(%{state | queue: new_queue})

        true ->
          queued_keys = MapSet.new(Enum.map(state.queue, & &1.key))
          already_present = MapSet.member?(queued_keys, notif.key) or
                            (state.current && state.current.key == notif.key)

          if already_present do
            state
          else
            invalidate_current = state.current != nil and
                                  notif.invalidates != nil and
                                  notif.key in (notif.invalidates || []) == false and
                                  state.current.key in (notif.invalidates || [])

            {new_current, new_timer} =
              if invalidate_current do
                cancel_timer(state.current_timer)
                {nil, nil}
              else
                {state.current, state.current_timer}
              end

            new_queue =
              state.queue
              |> Enum.reject(&(&1.priority == :immediate))
              |> invalidate(notif)
              |> Kernel.++([notif])

            process_queue(%{state |
              current: new_current,
              current_timer: new_timer,
              queue: new_queue
            })
          end
      end
    end
  end

  defp do_remove_notification(key, state) do
    is_current = state.current && state.current.key == key

    if is_current do
      cancel_timer(state.current_timer)
    end

    new_state = %{state |
      current: if(is_current, do: nil, else: state.current),
      current_timer: if(is_current, do: nil, else: state.current_timer),
      queue: Enum.reject(state.queue, &(&1.key == key))
    }

    if is_current, do: process_queue(new_state), else: new_state
  end

  # ── Private: queue processing ───────────────────────────────────────────

  defp process_queue(%{current: nil, queue: [next | rest]} = state) do
    timer = schedule_dismiss(next)
    %{state | current: next, queue: rest, current_timer: timer}
  end

  defp process_queue(state), do: state

  defp schedule_dismiss(notif) do
    timeout = notif[:timeout_ms] || @default_timeout_ms
    Process.send_after(self(), {:dismiss, notif.key}, timeout)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp invalidate(queue, notif) do
    case notif[:invalidates] do
      nil -> queue
      keys -> Enum.reject(queue, &(&1.key in keys))
    end
  end

  defp maybe_requeue_current(queue, nil), do: queue

  defp maybe_requeue_current(queue, current) do
    [current | queue]
  end

  # ── Private: broadcast ──────────────────────────────────────────────────

  defp broadcast(state) do
    for pid <- state.subscribers do
      send(pid, {:notification_state_changed, state})
    end

    state
  end
end
