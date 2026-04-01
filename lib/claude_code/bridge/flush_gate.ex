defmodule ClaudeCode.Bridge.FlushGate do
  @moduledoc """
  State machine for gating message writes during an initial flush.

  Ported from: src/bridge/flushGate.ts

  When a bridge session starts, historical messages are flushed to the
  server via a single HTTP POST. During that flush, new messages must be
  queued to prevent them from arriving at the server interleaved with the
  historical messages.

  ## Lifecycle

      gate = FlushGate.new()
      FlushGate.start(gate)           # enqueue() → {:enqueued, gate}
      FlushGate.end_flush(gate)       # → {:drained, items, gate}
      FlushGate.drop(gate)            # discard queued items (permanent close)
      FlushGate.deactivate(gate)      # clear active flag, keep queue items
                                      # (transport replacement — new transport drains)

  ## Concurrency

  This is a simple struct-based state machine. It is NOT process-safe on its
  own. Callers that share it across processes must protect access with their
  own serialisation (e.g. a GenServer).
  """

  @type t :: %__MODULE__{
          active: boolean(),
          pending: [any()]
        }

  defstruct active: false, pending: []

  # ---------------------------------------------------------------------------
  # API
  # ---------------------------------------------------------------------------

  @doc "Create a new, inactive flush gate."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Return `true` if the flush is currently in progress."
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{active: a}), do: a

  @doc "Return the number of items currently queued."
  @spec pending_count(t()) :: non_neg_integer()
  def pending_count(%__MODULE__{pending: p}), do: length(p)

  @doc "Mark flush as in-progress. `enqueue/2` will start queuing items."
  @spec start(t()) :: t()
  def start(gate), do: %{gate | active: true}

  @doc """
  End the flush and return any queued items for draining.

  Returns `{items, updated_gate}`. Caller is responsible for sending the
  returned items in order.
  """
  @spec end_flush(t()) :: {[any()], t()}
  def end_flush(gate) do
    items = gate.pending
    {items, %{gate | active: false, pending: []}}
  end

  @doc """
  If the flush is active, queue the item(s) and return `{:enqueued, gate}`.
  If the flush is not active, return `{:passthrough, gate}` — caller should
  send directly.
  """
  @spec enqueue(t(), any() | [any()]) :: {:enqueued, t()} | {:passthrough, t()}
  def enqueue(gate, items) when is_list(items) do
    if gate.active do
      {:enqueued, %{gate | pending: gate.pending ++ items}}
    else
      {:passthrough, gate}
    end
  end

  def enqueue(gate, item), do: enqueue(gate, [item])

  @doc """
  Discard all queued items (permanent transport close).

  Returns `{dropped_count, updated_gate}`.
  """
  @spec drop(t()) :: {non_neg_integer(), t()}
  def drop(gate) do
    count = length(gate.pending)
    {count, %{gate | active: false, pending: []}}
  end

  @doc """
  Clear the active flag without dropping queued items.

  Used when the transport is replaced (onWorkReceived) — the new transport's
  flush will drain the pending items.
  """
  @spec deactivate(t()) :: t()
  def deactivate(gate), do: %{gate | active: false}
end
