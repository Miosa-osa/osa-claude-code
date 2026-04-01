defmodule ClaudeCode.State.Store do
  @moduledoc """
  Global session state GenServer.

  Ported from: src/state/store.ts, src/state/AppStateStore.ts

  Holds the single authoritative `AppState` for the running process. All reads
  and writes go through this server so state mutations are serialised and
  subscribers are always notified consistently.

  ## PubSub

  On every state change the store broadcasts `{:state_changed, new_state}` on
  the `ClaudeCode.PubSub` bus under the topic `"state:changed"`.  Subscribers
  call `subscribe/0` once; subsequent messages arrive as regular `handle_info`.

  ## Usage

      # Read current state
      state = ClaudeCode.State.Store.get_state()

      # Functional update (analogous to TS `store.setState(prev => ...)`)
      ClaudeCode.State.Store.update_state(fn prev ->
        ClaudeCode.State.AppState.append_message(prev, message)
      end)

      # Subscribe to changes in a GenServer
      ClaudeCode.State.Store.subscribe()
      # ...
      def handle_info({:state_changed, new_state}, state), do: ...
  """

  use GenServer

  alias ClaudeCode.State.AppState
  require Logger

  @pubsub ClaudeCode.PubSub
  @topic "state:changed"

  # ── Client API ─────────────────────────────────────────────────────────

  @doc """
  Returns the current `AppState`.
  """
  @spec get_state() :: AppState.t()
  def get_state do
    GenServer.call(__MODULE__, :get_state)
  end

  @doc """
  Applies `updater/1` to the current state and stores the result.

  The updater receives the current `AppState` and must return a new `AppState`.
  If the updater returns the same struct (by identity), no broadcast is emitted.

  Returns `:ok`.
  """
  @spec update_state((AppState.t() -> AppState.t())) :: :ok
  def update_state(updater) when is_function(updater, 1) do
    GenServer.call(__MODULE__, {:update_state, updater})
  end

  @doc """
  Replaces the state entirely with `new_state`.

  Equivalent to `update_state(fn _prev -> new_state end)`.
  """
  @spec set_state(AppState.t()) :: :ok
  def set_state(%AppState{} = new_state) do
    update_state(fn _prev -> new_state end)
  end

  @doc """
  Subscribes the calling process to state change notifications.

  After calling this, the caller will receive `{:state_changed, AppState.t()}`
  messages whenever the state changes.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe do
    Phoenix.PubSub.subscribe(@pubsub, @topic)
  end

  @doc """
  Unsubscribes the calling process from state change notifications.
  """
  @spec unsubscribe() :: :ok | {:error, term()}
  def unsubscribe do
    Phoenix.PubSub.unsubscribe(@pubsub, @topic)
  end

  # ── Convenience helpers ────────────────────────────────────────────────

  @doc """
  Returns a specific field from the current state without fetching the full struct.

  Useful for hot-path reads where only one field is needed.

      iex> ClaudeCode.State.Store.get_field(:permission_mode)
      :default
  """
  @spec get_field(atom()) :: term()
  def get_field(field) when is_atom(field) do
    get_state() |> Map.fetch!(field)
  end

  @doc """
  Merges `changes` (a map or keyword list) into the current state.

  Equivalent to `update_state(fn prev -> struct(prev, changes) end)`.
  """
  @spec merge(map() | keyword()) :: :ok
  def merge(changes) when is_map(changes) or is_list(changes) do
    update_state(fn prev -> struct(prev, changes) end)
  end

  # ── GenServer callbacks ────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    initial_state = Keyword.get(opts, :initial_state, AppState.new())
    GenServer.start_link(__MODULE__, initial_state, name: __MODULE__)
  end

  @impl true
  def init(%AppState{} = initial_state) do
    Logger.debug("[State.Store] initialised with permission_mode=#{inspect(initial_state.tool_permission_context.mode)}")
    {:ok, initial_state}
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, state, state}
  end

  @impl true
  def handle_call({:update_state, updater}, _from, old_state) do
    new_state = updater.(old_state)

    if new_state === old_state do
      # No structural change — skip broadcast (mirrors TS `Object.is` check)
      {:reply, :ok, old_state}
    else
      broadcast_change(new_state)
      {:reply, :ok, new_state}
    end
  end

  # ── Private helpers ─────────────────────────────────────────────────────

  defp broadcast_change(new_state) do
    Phoenix.PubSub.broadcast!(@pubsub, @topic, {:state_changed, new_state})
  end
end
