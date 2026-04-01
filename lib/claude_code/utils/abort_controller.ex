defmodule ClaudeCode.Utils.AbortController do
  @moduledoc """
  Abort signal propagation between parent and child operations.

  Ported from: src/utils/abortController.ts

  ## Overview

  Provides an Elixir analogue to the browser / Node.js `AbortController` /
  `AbortSignal` pattern.  Because Elixir processes already provide isolation
  and can receive cancellation messages, this module exposes a lightweight
  signal abstraction built on references and message passing.

  An "abort signal" is represented as `%ClaudeCode.Utils.AbortController.Signal{}`.
  A "controller" is `%ClaudeCode.Utils.AbortController{}` which holds a signal
  and the process/state needed to trigger it.

  ### Child controllers

  `create_child/1` returns a new controller whose signal is automatically
  aborted when the parent's signal is aborted.  Aborting the child does NOT
  affect the parent.

  ## Usage

      alias ClaudeCode.Utils.AbortController

      parent = AbortController.new()
      child  = AbortController.create_child(parent)

      AbortController.abort(parent)
      AbortController.aborted?(child.signal)  # => true
      AbortController.aborted?(parent.signal) # => true

  ## Key Functions

    * `new/0` — Create a fresh controller.
    * `create_child/1` — Create a child that inherits abort.
    * `abort/1` — Abort a controller (and propagate to children).
    * `aborted?/1` — Returns true when the signal is aborted.
    * `reason/1` — Returns the abort reason (or `nil`).
  """

  @enforce_keys [:signal, :_pid]
  defstruct [:signal, :_pid]

  @type t :: %__MODULE__{
          signal: Signal.t(),
          _pid: pid()
        }

  defmodule Signal do
    @moduledoc "Represents an abort signal (the readable side of an AbortController)."

    @enforce_keys [:ref]
    defstruct [:ref]

    @type t :: %__MODULE__{ref: reference()}
  end

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Creates a new `AbortController` with a fresh, non-aborted signal."
  @spec new() :: t()
  def new do
    ref = make_ref()
    # Store abort state in an ETS table keyed by ref
    ensure_table()
    :ets.insert(:claude_abort_signals, {ref, false, nil, []})
    pid = spawn(fn -> controller_loop(ref) end)
    %__MODULE__{signal: %Signal{ref: ref}, _pid: pid}
  end

  @doc """
  Creates a child controller that is aborted when `parent` is aborted.

  Aborting the child does NOT abort the parent.
  """
  @spec create_child(t()) :: t()
  def create_child(%__MODULE__{signal: parent_signal, _pid: parent_pid} = _parent) do
    child = new()

    if aborted?(parent_signal) do
      abort(child, reason(parent_signal))
    else
      # Register child in parent's listener list
      send(parent_pid, {:add_child, child._pid, child.signal.ref, reason(parent_signal)})
    end

    child
  end

  @doc """
  Aborts `controller` with an optional `reason`.

  All child controllers are also aborted.  Idempotent: aborting an already-
  aborted controller is a no-op.
  """
  @spec abort(t(), term()) :: :ok
  def abort(%__MODULE__{_pid: pid}, reason \\ nil) do
    send(pid, {:abort, reason})
    :ok
  end

  @doc "Returns `true` when `signal` has been aborted."
  @spec aborted?(Signal.t()) :: boolean()
  def aborted?(%Signal{ref: ref}) do
    case :ets.lookup(:claude_abort_signals, ref) do
      [{^ref, aborted, _reason, _children}] -> aborted
      _ -> false
    end
  end

  @doc "Returns the abort reason, or `nil` when not aborted."
  @spec reason(Signal.t()) :: term()
  def reason(%Signal{ref: ref}) do
    case :ets.lookup(:claude_abort_signals, ref) do
      [{^ref, _aborted, reason, _children}] -> reason
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Private — Controller process loop
  # ---------------------------------------------------------------------------

  defp controller_loop(ref) do
    receive do
      {:abort, abort_reason} ->
        case :ets.lookup(:claude_abort_signals, ref) do
          [{^ref, false, _, children}] ->
            :ets.update_element(:claude_abort_signals, ref, [
              {2, true},
              {3, abort_reason}
            ])

            # Propagate to children
            Enum.each(children, fn {child_pid, _child_ref} ->
              send(child_pid, {:abort, abort_reason})
            end)

          _ ->
            :ok
        end

        # Stay alive to handle late messages (no-op after abort)
        controller_loop(ref)

      {:add_child, child_pid, child_ref, _parent_reason} ->
        case :ets.lookup(:claude_abort_signals, ref) do
          [{^ref, false, _, children}] ->
            :ets.update_element(:claude_abort_signals, ref, {4, [{child_pid, child_ref} | children]})

          [{^ref, true, reason, _}] ->
            # Parent already aborted — propagate immediately
            send(child_pid, {:abort, reason})

          _ ->
            :ok
        end

        controller_loop(ref)
    end
  end

  @spec ensure_table() :: :ok
  defp ensure_table do
    case :ets.info(:claude_abort_signals) do
      :undefined ->
        :ets.new(:claude_abort_signals, [:named_table, :set, :public])
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
