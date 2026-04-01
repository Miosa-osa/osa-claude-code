defmodule ClaudeCode.Context.Voice do
  @moduledoc """
  Voice state context.

  Tracks recording / processing state for voice input, interim transcripts,
  audio level visualisation, and warm-up status.

  In the TypeScript source, `VoiceProvider` wraps a `Store<VoiceState>` in a
  React context.  Consumers subscribe to slices of the store with
  `useVoiceState(selector)` and write with `useSetVoiceState()`.

  Here the store is a `GenServer` backed by `ClaudeCode.State.Store` semantics:
  - `get_state/0` — synchronous read.
  - `update_state/1` — functional update.
  - `subscribe/0` — PubSub subscription.

  Ported from: src/context/voice.tsx
  """

  use GenServer
  require Logger

  @pubsub ClaudeCode.PubSub
  @topic "voice:state_changed"

  @type voice_status :: :idle | :recording | :processing

  @type voice_state :: %{
          voice_state: voice_status(),
          voice_error: String.t() | nil,
          voice_interim_transcript: String.t(),
          voice_audio_levels: [float()],
          voice_warming_up: boolean()
        }

  @default_state %{
    voice_state: :idle,
    voice_error: nil,
    voice_interim_transcript: "",
    voice_audio_levels: [],
    voice_warming_up: false
  }

  # ── Client API ──────────────────────────────────────────────────────────

  @doc "Returns the current voice state."
  @spec get_state(GenServer.server()) :: voice_state()
  def get_state(server \\ __MODULE__) do
    GenServer.call(server, :get_state)
  end

  @doc """
  Applies `updater` to the current state and stores the result.

  `updater` receives the current `voice_state` map and must return a new
  `voice_state` map.  Broadcasts `{:voice_state_changed, new_state}` if the
  state actually changed.

  Analogous to `store.setState(updater)` in the TypeScript source.
  """
  @spec update_state(GenServer.server(), (voice_state() -> voice_state())) :: :ok
  def update_state(server \\ __MODULE__, updater) when is_function(updater, 1) do
    GenServer.call(server, {:update_state, updater})
  end

  @doc """
  Subscribes the calling process to voice state changes.

  After calling this, the process receives
  `{:voice_state_changed, voice_state()}` on every change.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe do
    Phoenix.PubSub.subscribe(@pubsub, @topic)
  end

  @doc "Unsubscribes from voice state changes."
  @spec unsubscribe() :: :ok | {:error, term()}
  def unsubscribe do
    Phoenix.PubSub.unsubscribe(@pubsub, @topic)
  end

  # ── Convenience selectors ────────────────────────────────────────────────

  @doc """
  Returns a single field from the current voice state.

  Analogous to `useVoiceState(s => s.voiceState)`.
  """
  @spec get_field(atom()) :: term()
  def get_field(field) when is_atom(field) do
    get_state() |> Map.fetch!(field)
  end

  # ── GenServer lifecycle ─────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, :ok, name: name)
  end

  @impl true
  def init(:ok) do
    {:ok, @default_state}
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, state, state}
  end

  @impl true
  def handle_call({:update_state, updater}, _from, old_state) do
    new_state = updater.(old_state)

    if new_state === old_state do
      {:reply, :ok, old_state}
    else
      broadcast(new_state)
      {:reply, :ok, new_state}
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────

  defp broadcast(new_state) do
    Phoenix.PubSub.broadcast!(@pubsub, @topic, {:voice_state_changed, new_state})
  end
end
