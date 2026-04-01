defmodule ClaudeCode.Utils.Telemetry.PerfettoTracing do
  @moduledoc """
  Perfetto / Chrome Trace Event format tracing.

  Ported from: src/utils/telemetry/perfettoTracing.ts

  Generates traces in the Chrome Trace Event JSON format that can be viewed
  at ui.perfetto.dev or in Chrome's `chrome://tracing`.

  ## Activation

  Enable via the `CLAUDE_CODE_PERFETTO_TRACE` environment variable:
  - `CLAUDE_CODE_PERFETTO_TRACE=1` — write to
    `~/.claude/traces/trace-<session_id>.json`
  - `CLAUDE_CODE_PERFETTO_TRACE=/path/to/trace.json` — write to given path

  Set `CLAUDE_CODE_PERFETTO_WRITE_INTERVAL_S=<n>` for periodic live snapshots.

  ## Trace format

  Events follow the Chrome Trace Event spec:
  https://docs.google.com/document/d/1CvAClvFfyA5R-PhYUmn5OOQtYMH4h6I0nSsKchNAySU

  Phase codes used:
  - `"B"` — begin duration event
  - `"E"` — end duration event
  - `"i"` — instant event
  - `"C"` — counter event
  - `"M"` — metadata event
  """

  use GenServer

  require Logger

  # Maximum events kept in memory (oldest half is evicted when exceeded)
  @max_events 100_000
  # TTL for orphaned pending spans: 30 minutes
  @stale_span_ttl_ms 30 * 60 * 1000
  # Stale-span cleanup interval: 1 minute
  @cleanup_interval_ms 60_000

  # ── Structs ────────────────────────────────────────────────────────────

  defmodule TraceEvent do
    @moduledoc false
    @enforce_keys [:name, :cat, :ph, :ts, :pid, :tid]
    defstruct [:name, :cat, :ph, :ts, :pid, :tid, :dur, :args, :id, :scope]

    @type t :: %__MODULE__{
            name: String.t(),
            cat: String.t(),
            ph: String.t(),
            ts: number(),
            pid: integer(),
            tid: integer(),
            dur: number() | nil,
            args: map() | nil,
            id: String.t() | nil,
            scope: String.t() | nil
          }
  end

  defmodule PendingSpan do
    @moduledoc false
    @enforce_keys [:name, :category, :start_time, :pid, :tid]
    defstruct [:name, :category, :start_time, :pid, :tid, args: %{}]

    @type t :: %__MODULE__{
            name: String.t(),
            category: String.t(),
            start_time: number(),
            pid: integer(),
            tid: integer(),
            args: map()
          }
  end

  defmodule State do
    @moduledoc false
    defstruct enabled: false,
              trace_path: nil,
              start_time_ms: 0,
              metadata_events: [],
              events: [],
              pending_spans: %{},
              agent_registry: %{},
              agent_id_to_pid: %{},
              total_agent_count: 0,
              process_id_counter: 1,
              span_id_counter: 0,
              trace_written: false,
              write_timer: nil

    @type t :: %__MODULE__{}
  end

  # ── GenServer lifecycle ────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    {:ok, %State{}}
  end

  @impl GenServer
  def handle_call({:initialize}, _from, state) do
    env_value = System.get_env("CLAUDE_CODE_PERFETTO_TRACE")

    case env_value do
      nil ->
        {:reply, :disabled, state}

      v when v in ["0", "false", "no"] ->
        {:reply, :disabled, state}

      v ->
        trace_path =
          if v in ["1", "true", "yes"] do
            config_dir = System.get_env("HOME", "~") <> "/.claude/traces"
            session_id = System.get_env("CLAUDE_CODE_SESSION_ID", "unknown")
            "#{config_dir}/trace-#{session_id}.json"
          else
            v
          end

        # Schedule stale-span cleanup
        timer = Process.send_after(self(), :cleanup_tick, @cleanup_interval_ms)

        # Schedule periodic write if configured
        write_timer =
          case Integer.parse(System.get_env("CLAUDE_CODE_PERFETTO_WRITE_INTERVAL_S", "")) do
            {n, ""} when n > 0 ->
              Process.send_after(self(), :periodic_write, n * 1000)

            _ ->
              nil
          end

        new_state = %State{
          state
          | enabled: true,
            trace_path: trace_path,
            start_time_ms: :os.system_time(:millisecond),
            write_timer: write_timer
        }

        # Emit main-process metadata
        new_state = emit_process_metadata(new_state, 1, "main", nil)

        _ = timer
        {:reply, {:ok, trace_path}, new_state}
    end
  end

  def handle_call(:enabled?, _from, state) do
    {:reply, state.enabled, state}
  end

  def handle_call({:start_llm_request, args}, _from, state) do
    if state.enabled do
      {span_id, new_state} = do_start_llm_request(state, args)
      {:reply, span_id, new_state}
    else
      {:reply, "", state}
    end
  end

  def handle_call({:end_llm_request, span_id, metadata}, _from, state) do
    if state.enabled do
      new_state = do_end_llm_request(state, span_id, metadata)
      {:reply, :ok, new_state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:start_tool, tool_name, args}, _from, state) do
    if state.enabled do
      {span_id, new_state} = do_start_tool(state, tool_name, args)
      {:reply, span_id, new_state}
    else
      {:reply, "", state}
    end
  end

  def handle_call({:end_tool, span_id, metadata}, _from, state) do
    if state.enabled do
      new_state = do_end_tool(state, span_id, metadata)
      {:reply, :ok, new_state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:start_interaction, user_prompt}, _from, state) do
    if state.enabled do
      {span_id, new_state} = do_start_interaction(state, user_prompt)
      {:reply, span_id, new_state}
    else
      {:reply, "", state}
    end
  end

  def handle_call({:end_interaction, span_id}, _from, state) do
    if state.enabled do
      new_state = do_end_span(state, span_id, %{})
      {:reply, :ok, new_state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:start_user_input, context}, _from, state) do
    if state.enabled do
      {span_id, new_state} = do_start_user_input(state, context)
      {:reply, span_id, new_state}
    else
      {:reply, "", state}
    end
  end

  def handle_call({:end_user_input, span_id, metadata}, _from, state) do
    if state.enabled do
      new_state = do_end_span(state, span_id, metadata)
      {:reply, :ok, new_state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:emit_instant, name, category, args}, _from, state) do
    if state.enabled do
      {pid, tid} = get_current_agent_ids(state)
      ts = get_timestamp(state)

      event = %TraceEvent{
        name: name,
        cat: category,
        ph: "i",
        ts: ts,
        pid: pid,
        tid: tid,
        args: args
      }

      {:reply, :ok, append_event(state, event)}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:register_agent, agent_id, agent_name, parent_agent_id}, _from, state) do
    if state.enabled do
      counter = state.process_id_counter + 1
      thread_id = string_to_numeric_hash(agent_name)

      new_state = %State{
        state
        | agent_id_to_pid: Map.put(state.agent_id_to_pid, agent_id, counter),
          agent_registry: Map.put(state.agent_registry, agent_id, %{
            agent_id: agent_id,
            agent_name: agent_name,
            parent_agent_id: parent_agent_id,
            process_id: counter,
            thread_id: thread_id
          }),
          process_id_counter: counter,
          total_agent_count: state.total_agent_count + 1
      }

      new_state = emit_process_metadata(new_state, counter, agent_name, parent_agent_id)
      {:reply, :ok, new_state}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:unregister_agent, agent_id}, _from, state) do
    new_state = %State{
      state
      | agent_id_to_pid: Map.delete(state.agent_id_to_pid, agent_id),
        agent_registry: Map.delete(state.agent_registry, agent_id)
    }

    {:reply, :ok, new_state}
  end

  def handle_call(:write_trace, _from, state) do
    new_state = do_write_trace(state)
    {:reply, :ok, new_state}
  end

  def handle_call(:get_events, _from, state) do
    all_events = state.metadata_events ++ state.events
    {:reply, all_events, state}
  end

  def handle_call(:reset, _from, _state) do
    {:reply, :ok, %State{}}
  end

  @impl GenServer
  def handle_info(:cleanup_tick, state) do
    new_state = evict_stale_spans(state)
    new_state = evict_oldest_events(new_state)
    Process.send_after(self(), :cleanup_tick, @cleanup_interval_ms)
    {:noreply, new_state}
  end

  def handle_info(:periodic_write, state) do
    new_state = do_periodic_write(state)

    write_interval =
      case Integer.parse(System.get_env("CLAUDE_CODE_PERFETTO_WRITE_INTERVAL_S", "")) do
        {n, ""} when n > 0 -> n * 1000
        _ -> nil
      end

    if write_interval do
      Process.send_after(self(), :periodic_write, write_interval)
    end

    {:noreply, new_state}
  end

  # ── Public API ─────────────────────────────────────────────────────────

  @doc "Initialize Perfetto tracing from environment variables."
  @spec initialize() :: :ok | {:ok, String.t()} | :disabled
  def initialize do
    GenServer.call(__MODULE__, {:initialize})
  end

  @doc "Return `true` when Perfetto tracing is active."
  @spec enabled?() :: boolean()
  def enabled? do
    GenServer.call(__MODULE__, :enabled?)
  end

  @doc "Start an LLM request span."
  @spec start_llm_request_span(map()) :: String.t()
  def start_llm_request_span(args) do
    GenServer.call(__MODULE__, {:start_llm_request, args})
  end

  @doc "End an LLM request span."
  @spec end_llm_request_span(String.t(), map()) :: :ok
  def end_llm_request_span(span_id, metadata) do
    GenServer.call(__MODULE__, {:end_llm_request, span_id, metadata})
  end

  @doc "Start a tool execution span."
  @spec start_tool_span(String.t(), map()) :: String.t()
  def start_tool_span(tool_name, args \\ %{}) do
    GenServer.call(__MODULE__, {:start_tool, tool_name, args})
  end

  @doc "End a tool execution span."
  @spec end_tool_span(String.t(), map()) :: :ok
  def end_tool_span(span_id, metadata \\ %{}) do
    GenServer.call(__MODULE__, {:end_tool, span_id, metadata})
  end

  @doc "Start an interaction span."
  @spec start_interaction_span(String.t() | nil) :: String.t()
  def start_interaction_span(user_prompt \\ nil) do
    GenServer.call(__MODULE__, {:start_interaction, user_prompt})
  end

  @doc "End an interaction span."
  @spec end_interaction_span(String.t()) :: :ok
  def end_interaction_span(span_id) do
    GenServer.call(__MODULE__, {:end_interaction, span_id})
  end

  @doc "Start a 'waiting for user input' span."
  @spec start_user_input_span(String.t() | nil) :: String.t()
  def start_user_input_span(context \\ nil) do
    GenServer.call(__MODULE__, {:start_user_input, context})
  end

  @doc "End a user-input span."
  @spec end_user_input_span(String.t(), map()) :: :ok
  def end_user_input_span(span_id, metadata \\ %{}) do
    GenServer.call(__MODULE__, {:end_user_input, span_id, metadata})
  end

  @doc "Emit an instant (marker) event."
  @spec emit_instant(String.t(), String.t(), map()) :: :ok
  def emit_instant(name, category, args \\ %{}) do
    GenServer.call(__MODULE__, {:emit_instant, name, category, args})
  end

  @doc "Register a subagent in the trace."
  @spec register_agent(String.t(), String.t(), String.t() | nil) :: :ok
  def register_agent(agent_id, agent_name, parent_agent_id \\ nil) do
    GenServer.call(__MODULE__, {:register_agent, agent_id, agent_name, parent_agent_id})
  end

  @doc "Unregister a subagent."
  @spec unregister_agent(String.t()) :: :ok
  def unregister_agent(agent_id) do
    GenServer.call(__MODULE__, {:unregister_agent, agent_id})
  end

  @doc "Write the trace to disk now."
  @spec write_trace() :: :ok
  def write_trace do
    GenServer.call(__MODULE__, :write_trace)
  end

  @doc "Return all recorded events (for testing)."
  @spec get_events() :: [TraceEvent.t()]
  def get_events do
    GenServer.call(__MODULE__, :get_events)
  end

  @doc "Reset all tracer state (for testing)."
  @spec reset() :: :ok
  def reset do
    GenServer.call(__MODULE__, :reset)
  end

  # ── Private implementation ─────────────────────────────────────────────

  @spec get_timestamp(State.t()) :: number()
  defp get_timestamp(state) do
    (:os.system_time(:millisecond) - state.start_time_ms) * 1000
  end

  @spec next_span_id(State.t()) :: {String.t(), State.t()}
  defp next_span_id(state) do
    counter = state.span_id_counter + 1
    {"span_#{counter}", %State{state | span_id_counter: counter}}
  end

  @spec get_current_agent_ids(State.t()) :: {integer(), integer()}
  defp get_current_agent_ids(state) do
    agent_id = System.get_env("CLAUDE_CODE_AGENT_ID")

    case agent_id && Map.get(state.agent_registry, agent_id) do
      nil -> {1, 1}
      info -> {info.process_id, info.thread_id}
    end
  end

  @spec string_to_numeric_hash(String.t()) :: integer()
  defp string_to_numeric_hash(str) do
    # DJB2 hash
    result =
      String.to_charlist(str)
      |> Enum.reduce(5381, fn c, acc ->
        rem(acc * 33 + c, 4_294_967_296)
      end)

    max(result, 1)
  end

  @spec append_event(State.t(), TraceEvent.t()) :: State.t()
  defp append_event(state, event) do
    %State{state | events: state.events ++ [event]}
  end

  @spec emit_process_metadata(State.t(), integer(), String.t(), String.t() | nil) :: State.t()
  defp emit_process_metadata(state, process_id, agent_name, parent_agent_id) do
    thread_id = string_to_numeric_hash(agent_name)

    metadata = [
      %TraceEvent{
        name: "process_name",
        cat: "__metadata",
        ph: "M",
        ts: 0,
        pid: process_id,
        tid: 0,
        args: %{"name" => agent_name}
      },
      %TraceEvent{
        name: "thread_name",
        cat: "__metadata",
        ph: "M",
        ts: 0,
        pid: process_id,
        tid: thread_id,
        args: %{"name" => agent_name}
      }
    ]

    metadata =
      if parent_agent_id do
        metadata ++
          [
            %TraceEvent{
              name: "parent_agent",
              cat: "__metadata",
              ph: "M",
              ts: 0,
              pid: process_id,
              tid: 0,
              args: %{"parent_agent_id" => parent_agent_id}
            }
          ]
      else
        metadata
      end

    %State{state | metadata_events: state.metadata_events ++ metadata}
  end

  @spec do_start_llm_request(State.t(), map()) :: {String.t(), State.t()}
  defp do_start_llm_request(state, args) do
    {span_id, state} = next_span_id(state)
    ts = get_timestamp(state)
    {pid, tid} = get_current_agent_ids(state)

    pending = %PendingSpan{
      name: "API Call",
      category: "api",
      start_time: ts,
      pid: pid,
      tid: tid,
      args: %{
        "model" => args[:model],
        "query_source" => args[:query_source],
        "is_speculative" => args[:is_speculative] || false
      }
    }

    begin_event = %TraceEvent{
      name: "API Call",
      cat: "api",
      ph: "B",
      ts: ts,
      pid: pid,
      tid: tid,
      args: pending.args
    }

    state = %State{state | pending_spans: Map.put(state.pending_spans, span_id, pending)}
    state = append_event(state, begin_event)
    {span_id, state}
  end

  @spec do_end_llm_request(State.t(), String.t(), map()) :: State.t()
  defp do_end_llm_request(state, span_id, metadata) do
    case Map.get(state.pending_spans, span_id) do
      nil ->
        state

      pending ->
        end_time = get_timestamp(state)
        duration_us = end_time - pending.start_time
        duration_ms = duration_us / 1000

        ttft_ms = metadata[:ttft_ms]
        ttlt_ms = metadata[:ttlt_ms]
        prompt_tokens = metadata[:prompt_tokens]
        output_tokens = metadata[:output_tokens]
        cache_read_tokens = metadata[:cache_read_tokens]

        itps =
          if ttft_ms && prompt_tokens && ttft_ms > 0 do
            Float.round(prompt_tokens / (ttft_ms / 1000) * 100) / 100
          end

        sampling_ms = if ttlt_ms && ttft_ms, do: ttlt_ms - ttft_ms

        otps =
          if sampling_ms && output_tokens && sampling_ms > 0 do
            Float.round(output_tokens / (sampling_ms / 1000) * 100) / 100
          end

        cache_hit_rate =
          if cache_read_tokens && prompt_tokens && prompt_tokens > 0 do
            Float.round(cache_read_tokens / prompt_tokens * 10000) / 100
          end

        args =
          Map.merge(pending.args, %{
            "ttft_ms" => ttft_ms,
            "ttlt_ms" => ttlt_ms,
            "prompt_tokens" => prompt_tokens,
            "output_tokens" => output_tokens,
            "cache_read_tokens" => cache_read_tokens,
            "cache_creation_tokens" => metadata[:cache_creation_tokens],
            "success" => Map.get(metadata, :success, true),
            "error" => metadata[:error],
            "duration_ms" => duration_ms,
            "itps" => itps,
            "otps" => otps,
            "cache_hit_rate_pct" => cache_hit_rate
          })

        end_event = %TraceEvent{
          name: pending.name,
          cat: pending.category,
          ph: "E",
          ts: end_time,
          pid: pending.pid,
          tid: pending.tid,
          args: args
        }

        state = append_event(state, end_event)
        %State{state | pending_spans: Map.delete(state.pending_spans, span_id)}
    end
  end

  @spec do_start_tool(State.t(), String.t(), map()) :: {String.t(), State.t()}
  defp do_start_tool(state, tool_name, extra_args) do
    {span_id, state} = next_span_id(state)
    ts = get_timestamp(state)
    {pid, tid} = get_current_agent_ids(state)

    args = Map.merge(%{"tool_name" => tool_name}, extra_args)

    pending = %PendingSpan{
      name: "Tool: #{tool_name}",
      category: "tool",
      start_time: ts,
      pid: pid,
      tid: tid,
      args: args
    }

    begin_event = %TraceEvent{
      name: "Tool: #{tool_name}",
      cat: "tool",
      ph: "B",
      ts: ts,
      pid: pid,
      tid: tid,
      args: args
    }

    state = %State{state | pending_spans: Map.put(state.pending_spans, span_id, pending)}
    state = append_event(state, begin_event)
    {span_id, state}
  end

  @spec do_end_tool(State.t(), String.t(), map()) :: State.t()
  defp do_end_tool(state, span_id, metadata) do
    do_end_span(state, span_id, metadata)
  end

  @spec do_start_interaction(State.t(), String.t() | nil) :: {String.t(), State.t()}
  defp do_start_interaction(state, user_prompt) do
    {span_id, state} = next_span_id(state)
    ts = get_timestamp(state)
    {pid, tid} = get_current_agent_ids(state)

    args = %{"user_prompt_length" => if(user_prompt, do: String.length(user_prompt), else: 0)}

    pending = %PendingSpan{
      name: "Interaction",
      category: "interaction",
      start_time: ts,
      pid: pid,
      tid: tid,
      args: args
    }

    begin_event = %TraceEvent{
      name: "Interaction",
      cat: "interaction",
      ph: "B",
      ts: ts,
      pid: pid,
      tid: tid,
      args: args
    }

    state = %State{state | pending_spans: Map.put(state.pending_spans, span_id, pending)}
    state = append_event(state, begin_event)
    {span_id, state}
  end

  @spec do_start_user_input(State.t(), String.t() | nil) :: {String.t(), State.t()}
  defp do_start_user_input(state, context) do
    {span_id, state} = next_span_id(state)
    ts = get_timestamp(state)
    {pid, tid} = get_current_agent_ids(state)

    args = %{"context" => context}

    pending = %PendingSpan{
      name: "Waiting for User Input",
      category: "user_input",
      start_time: ts,
      pid: pid,
      tid: tid,
      args: args
    }

    begin_event = %TraceEvent{
      name: "Waiting for User Input",
      cat: "user_input",
      ph: "B",
      ts: ts,
      pid: pid,
      tid: tid,
      args: args
    }

    state = %State{state | pending_spans: Map.put(state.pending_spans, span_id, pending)}
    state = append_event(state, begin_event)
    {span_id, state}
  end

  @spec do_end_span(State.t(), String.t(), map()) :: State.t()
  defp do_end_span(state, span_id, extra_args) do
    case Map.get(state.pending_spans, span_id) do
      nil ->
        state

      pending ->
        end_time = get_timestamp(state)
        duration_ms = (end_time - pending.start_time) / 1000

        args =
          Map.merge(pending.args, Map.merge(extra_args, %{"duration_ms" => duration_ms}))

        end_event = %TraceEvent{
          name: pending.name,
          cat: pending.category,
          ph: "E",
          ts: end_time,
          pid: pending.pid,
          tid: pending.tid,
          args: args
        }

        state = append_event(state, end_event)
        %State{state | pending_spans: Map.delete(state.pending_spans, span_id)}
    end
  end

  @spec evict_stale_spans(State.t()) :: State.t()
  defp evict_stale_spans(state) do
    now = get_timestamp(state)
    ttl_us = @stale_span_ttl_ms * 1000

    {fresh, stale} =
      Map.split_with(state.pending_spans, fn {_id, span} ->
        now - span.start_time <= ttl_us
      end)

    eviction_events =
      Enum.map(stale, fn {_id, pending} ->
        %TraceEvent{
          name: pending.name,
          cat: pending.category,
          ph: "E",
          ts: now,
          pid: pending.pid,
          tid: pending.tid,
          args: Map.put(pending.args, "evicted", true)
        }
      end)

    new_events = state.events ++ eviction_events
    %State{state | pending_spans: fresh, events: new_events}
  end

  @spec evict_oldest_events(State.t()) :: State.t()
  defp evict_oldest_events(state) do
    if length(state.events) < @max_events do
      state
    else
      half = div(@max_events, 2)
      {dropped, kept} = Enum.split(state.events, half)

      marker_ts = (List.last(dropped) || %{ts: 0}).ts

      marker = %TraceEvent{
        name: "trace_truncated",
        cat: "__metadata",
        ph: "i",
        ts: marker_ts,
        pid: 1,
        tid: 0,
        args: %{"dropped_events" => length(dropped)}
      }

      Logger.debug("[Perfetto] Evicted #{length(dropped)} oldest events (cap #{@max_events})")
      %State{state | events: [marker | kept]}
    end
  end

  @spec build_trace_document(State.t()) :: String.t()
  defp build_trace_document(state) do
    all_events =
      (state.metadata_events ++ state.events)
      |> Enum.map(&Map.from_struct/1)
      |> Enum.map(fn e -> Map.reject(e, fn {_k, v} -> is_nil(v) end) end)

    Jason.encode!(%{
      traceEvents: all_events,
      metadata: %{
        trace_start_time: DateTime.from_unix!(state.start_time_ms, :millisecond) |> DateTime.to_iso8601(),
        agent_count: state.total_agent_count,
        total_event_count: length(state.metadata_events) + length(state.events)
      }
    })
  end

  @spec do_write_trace(State.t()) :: State.t()
  defp do_write_trace(%State{enabled: false} = state), do: state
  defp do_write_trace(%State{trace_path: nil} = state), do: state
  defp do_write_trace(%State{trace_written: true} = state), do: state

  defp do_write_trace(state) do
    # Close any open spans
    state = close_open_spans(state)
    dir = Path.dirname(state.trace_path)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(state.trace_path, build_trace_document(state)) do
      Logger.debug("[Perfetto] Trace finalized at: #{state.trace_path}")
      %State{state | trace_written: true}
    else
      {:error, reason} ->
        Logger.warning("[Perfetto] Failed to write trace: #{inspect(reason)}")
        state
    end
  end

  @spec do_periodic_write(State.t()) :: State.t()
  defp do_periodic_write(%State{enabled: false} = state), do: state
  defp do_periodic_write(%State{trace_path: nil} = state), do: state
  defp do_periodic_write(%State{trace_written: true} = state), do: state

  defp do_periodic_write(state) do
    dir = Path.dirname(state.trace_path)

    case File.mkdir_p(dir) do
      :ok ->
        case File.write(state.trace_path, build_trace_document(state)) do
          :ok ->
            Logger.debug("[Perfetto] Periodic write: #{length(state.events)} events to #{state.trace_path}")
            state

          {:error, reason} ->
            Logger.warning("[Perfetto] Periodic write failed: #{inspect(reason)}")
            state
        end

      {:error, reason} ->
        Logger.warning("[Perfetto] Periodic write: could not create dir: #{inspect(reason)}")
        state
    end
  end

  @spec close_open_spans(State.t()) :: State.t()
  defp close_open_spans(state) do
    now = get_timestamp(state)

    {events, pending} =
      Enum.reduce(state.pending_spans, {state.events, %{}}, fn {_id, pending}, {evs, _pend} ->
        end_event = %TraceEvent{
          name: pending.name,
          cat: pending.category,
          ph: "E",
          ts: now,
          pid: pending.pid,
          tid: pending.tid,
          args: Map.put(pending.args, "incomplete", true)
        }

        {evs ++ [end_event], %{}}
      end)

    %State{state | events: events, pending_spans: pending}
  end
end
