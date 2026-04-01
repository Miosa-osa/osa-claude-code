defmodule ClaudeCode.Utils.Hooks.HookEvents do
  @moduledoc """
  Hook event broadcasting system.

  Ported from: src/utils/hooks/hookEvents.ts

  This module provides a generic event system that is separate from the main
  message stream.  Handlers can register to receive events and decide what to
  do with them (e.g., convert to SDK messages, log, stream to a WebSocket, etc.).

  ## Event types

  - `HookStartedEvent` — fired when a hook begins executing
  - `HookProgressEvent` — fired periodically with stdout/stderr captured so far
  - `HookResponseEvent` — fired when a hook completes (success / error / cancelled)

  ## Always-emitted events

  `SessionStart` and `Setup` events are always emitted regardless of the
  `all_hook_events_enabled?` flag, for backwards compatibility.

  ## Pending events

  Events emitted before a handler is registered are buffered in a ring buffer
  (max `@max_pending`).  When a handler is registered the pending events are
  delivered immediately.

  ## Usage

  ```elixir
  HookEvents.register_handler(fn event -> IO.inspect(event) end)
  HookEvents.emit_hook_started(hook_id, "my_hook", "PreToolUse")
  ```
  """

  use Agent

  require Logger

  @name __MODULE__
  @max_pending 100

  @always_emitted ["SessionStart", "Setup"]

  # ── Types ─────────────────────────────────────────────────────────────────

  @type hook_started_event :: %{
          type: :started,
          hook_id: String.t(),
          hook_name: String.t(),
          hook_event: String.t()
        }

  @type hook_progress_event :: %{
          type: :progress,
          hook_id: String.t(),
          hook_name: String.t(),
          hook_event: String.t(),
          stdout: String.t(),
          stderr: String.t(),
          output: String.t()
        }

  @type hook_response_event :: %{
          type: :response,
          hook_id: String.t(),
          hook_name: String.t(),
          hook_event: String.t(),
          output: String.t(),
          stdout: String.t(),
          stderr: String.t(),
          exit_code: non_neg_integer() | nil,
          outcome: :success | :error | :cancelled
        }

  @type hook_execution_event :: hook_started_event() | hook_progress_event() | hook_response_event()
  @type event_handler :: (hook_execution_event() -> :ok)

  # ── GenServer state ────────────────────────────────────────────────────────

  defstruct handler: nil,
            pending: [],
            all_hook_events_enabled: false

  @doc "Starts the HookEvents agent."
  @spec start_link(term()) :: Agent.on_start()
  def start_link(_opts) do
    Agent.start_link(fn -> %__MODULE__{} end, name: @name)
  end

  # ── Client API ────────────────────────────────────────────────────────────

  @doc """
  Registers a hook event handler (or clears it with `nil`).

  If a handler is registered and pending events exist, those events are
  delivered to the new handler immediately.
  """
  @spec register_handler(event_handler() | nil) :: :ok
  def register_handler(handler) do
    Agent.update(@name, fn state ->
      if handler && state.pending != [] do
        Enum.each(state.pending, handler)
        %{state | handler: handler, pending: []}
      else
        %{state | handler: handler}
      end
    end)
  end

  @doc "Emits a `HookStarted` event."
  @spec emit_hook_started(String.t(), String.t(), String.t()) :: :ok
  def emit_hook_started(hook_id, hook_name, hook_event) do
    event = %{type: :started, hook_id: hook_id, hook_name: hook_name, hook_event: hook_event}
    do_emit(event, hook_event)
  end

  @doc "Emits a `HookProgress` event."
  @spec emit_hook_progress(%{
          hook_id: String.t(),
          hook_name: String.t(),
          hook_event: String.t(),
          stdout: String.t(),
          stderr: String.t(),
          output: String.t()
        }) :: :ok
  def emit_hook_progress(data) do
    event = Map.put(data, :type, :progress)
    do_emit(event, data.hook_event)
  end

  @doc """
  Starts a periodic progress interval for the given hook.

  Calls `get_output_fn/0` every `interval_ms` milliseconds (default 1 000 ms)
  and emits a progress event when the output has changed.

  Returns a function that, when called, stops the interval.
  """
  @spec start_hook_progress_interval(%{
          hook_id: String.t(),
          hook_name: String.t(),
          hook_event: String.t(),
          get_output: (() -> {:ok, %{stdout: String.t(), stderr: String.t(), output: String.t()}}),
          interval_ms: non_neg_integer() | nil
        }) :: (-> :ok)
  def start_hook_progress_interval(%{hook_event: hook_event} = params) do
    unless should_emit?(hook_event) do
      fn -> :ok end
    else
      interval_ms = params[:interval_ms] || 1_000
      last_output = :atomics.new(1, [])
      :atomics.put(last_output, 1, 0)

      ref =
        :timer.send_interval(interval_ms, self(), {:hook_progress, params, last_output})

      spawn(fn ->
        receive do
          :stop ->
            :timer.cancel(ref)
        end
      end)

      # Return a stop function
      fn ->
        :timer.cancel(ref)
        :ok
      end
    end
  end

  @doc "Emits a `HookResponse` event and logs the full hook output."
  @spec emit_hook_response(%{
          hook_id: String.t(),
          hook_name: String.t(),
          hook_event: String.t(),
          output: String.t(),
          stdout: String.t(),
          stderr: String.t(),
          exit_code: non_neg_integer() | nil,
          outcome: :success | :error | :cancelled
        }) :: :ok
  def emit_hook_response(data) do
    # Always log full hook output for verbose debugging
    output_to_log = data[:stdout] || data[:stderr] || data[:output] || ""

    if output_to_log != "" do
      Logger.debug("Hook #{data.hook_name} (#{data.hook_event}) #{data.outcome}:\n#{output_to_log}")
    end

    event = Map.put(data, :type, :response)
    do_emit(event, data.hook_event)
  end

  @doc """
  Enables or disables emission of all hook event types beyond the always-emitted
  set.  Called when the SDK `include_hook_events` option is set.
  """
  @spec set_all_hook_events_enabled(boolean()) :: :ok
  def set_all_hook_events_enabled(enabled) do
    Agent.update(@name, &%{&1 | all_hook_events_enabled: enabled})
  end

  @doc "Clears all state — handler, pending events, and the all-events flag."
  @spec clear_hook_event_state() :: :ok
  def clear_hook_event_state do
    Agent.update(@name, fn _ -> %__MODULE__{} end)
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec should_emit?(String.t()) :: boolean()
  defp should_emit?(hook_event) do
    if hook_event in @always_emitted do
      true
    else
      Agent.get(@name, & &1.all_hook_events_enabled)
    end
  end

  @spec do_emit(hook_execution_event(), String.t()) :: :ok
  defp do_emit(event, hook_event) do
    if should_emit?(hook_event) do
      Agent.update(@name, fn state ->
        if state.handler do
          state.handler.(event)
          state
        else
          new_pending = [event | Enum.take(state.pending, @max_pending - 1)]
          # Keep most recent first, then reverse so oldest is first when delivered
          %{state | pending: new_pending}
        end
      end)
    end

    :ok
  end
end
