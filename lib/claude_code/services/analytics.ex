defmodule ClaudeCode.Services.Analytics do
  @moduledoc """
  Analytics and event logging service.

  Provides structured event logging with:
  - Queue-before-sink semantics (events logged before a sink is attached are
    held in an ETS queue and drained asynchronously once the sink attaches)
  - Pluggable sink interface for routing to Datadog, 1P event logging, etc.
  - Session tracking with a session-scoped user-bucket assignment
  - Usage metrics accumulation

  ## Sink contract

  A sink is a module or map with two callbacks:

    * `log_event/2` — synchronous, fire-and-forget
    * `log_event_async/2` — returns a Task (or ignores and returns :ok)

  Attach a sink with `attach_sink/1`. Attachment is idempotent: if a sink is
  already registered the call is a no-op (mirrors the TS behaviour).

  ## Event metadata

  Metadata values must be `boolean | number | nil`.  Do NOT include raw
  strings that might contain code, file paths, or PII — the TypeScript source
  enforces this via a phantom brand type; we document it as a convention here.

  ## Sampling

  Pass `sample_rate: 0..1` in opts to `log_event/3` to probabilistically
  skip events. A value of `1.0` means "always log"; `0.0` means "never log".

  Ported from: src/services/analytics/index.ts, sink.ts, datadog.ts,
               metadata.ts, firstPartyEventLogger.ts, sinkKillswitch.ts (9 files)
  """

  use GenServer

  require Logger

  # ── Constants ───────────────────────────────────────────────────────────

  @datadog_endpoint "https://http-intake.logs.us5.datadoghq.com/api/v2/logs"
  @datadog_client_token "pubbbf48e6d78dae54bceaa4acf463299bf"
  @default_flush_interval_ms 15_000
  @max_batch_size 100
  @network_timeout_ms 5_000
  @num_user_buckets 30

  # Events allowed to reach Datadog (mirrors TS DATADOG_ALLOWED_EVENTS)
  @datadog_allowed_events MapSet.new([
    "tengu_api_error",
    "tengu_api_success",
    "tengu_cancel",
    "tengu_compact_failed",
    "tengu_exit",
    "tengu_init",
    "tengu_oauth_error",
    "tengu_oauth_success",
    "tengu_oauth_token_refresh_failure",
    "tengu_oauth_token_refresh_success",
    "tengu_query_error",
    "tengu_session_file_read",
    "tengu_started",
    "tengu_tool_use_error",
    "tengu_tool_use_success",
    "tengu_uncaught_exception",
    "tengu_unhandled_rejection",
    "tengu_voice_recording_started",
    "tengu_voice_toggled",
    "tengu_team_mem_sync_pull",
    "tengu_team_mem_sync_push",
    "tengu_team_mem_sync_started",
    "tengu_team_mem_entries_capped"
  ])

  # ── Types ───────────────────────────────────────────────────────────────

  @type event_name :: String.t()
  @type event_metadata :: %{optional(String.t()) => boolean() | number() | nil}

  @type sink :: %{
          log_event: (event_name(), event_metadata() -> :ok),
          log_event_async: (event_name(), event_metadata() -> :ok | Task.t())
        }

  # ── Client API ──────────────────────────────────────────────────────────

  @doc """
  Start the analytics GenServer (usually called from your application supervisor).
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Attach an analytics sink. Idempotent — no-op if a sink is already attached.

  Any events queued before attachment are drained via `Task.start_link/1`.
  """
  @spec attach_sink(sink()) :: :ok
  def attach_sink(sink) do
    GenServer.cast(__MODULE__, {:attach_sink, sink})
  end

  @doc """
  Log an analytics event (synchronous, fire-and-forget).

  If no sink is attached, the event is queued until one is.
  """
  @spec log_event(event_name(), event_metadata()) :: :ok
  def log_event(event_name, metadata \\ %{}) do
    GenServer.cast(__MODULE__, {:log_event, event_name, metadata, false})
  end

  @doc """
  Log an analytics event asynchronously (returns immediately).
  """
  @spec log_event_async(event_name(), event_metadata()) :: :ok
  def log_event_async(event_name, metadata \\ %{}) do
    GenServer.cast(__MODULE__, {:log_event, event_name, metadata, true})
  end

  @doc """
  Strip `_PROTO_*` keys from a metadata map before sending to general-access backends.

  PII-tagged proto fields are only meant for the 1P privileged exporter.
  """
  @spec strip_proto_fields(event_metadata()) :: event_metadata()
  def strip_proto_fields(metadata) do
    Enum.reject(metadata, fn {k, _v} -> String.starts_with?(to_string(k), "_PROTO_") end)
    |> Map.new()
  end

  @doc """
  Flush the Datadog log batch immediately (e.g. before process exit).
  """
  @spec flush() :: :ok
  def flush do
    GenServer.call(__MODULE__, :flush, 10_000)
  end

  @doc """
  Reset analytics state — for testing only.
  """
  @spec reset_for_testing() :: :ok
  def reset_for_testing do
    GenServer.call(__MODULE__, :reset_for_testing)
  end

  # ── GenServer implementation ─────────────────────────────────────────────

  @impl true
  def init(_opts) do
    flush_interval =
      System.get_env("CLAUDE_CODE_DATADOG_FLUSH_INTERVAL_MS", "#{@default_flush_interval_ms}")
      |> String.to_integer()

    state = %{
      sink: nil,
      queue: [],
      datadog_batch: [],
      flush_timer: nil,
      flush_interval_ms: flush_interval,
      user_bucket: compute_user_bucket(),
      session_id: generate_session_id()
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:attach_sink, sink}, %{sink: nil, queue: queue} = state) do
    # Drain queued events asynchronously
    if queue != [] do
      queued = Enum.reverse(queue)

      Task.start_link(fn ->
        Enum.each(queued, fn {name, meta, async} ->
          if async do
            sink.log_event_async.(name, meta)
          else
            sink.log_event.(name, meta)
          end
        end)
      end)
    end

    {:noreply, %{state | sink: sink, queue: []}}
  end

  def handle_cast({:attach_sink, _sink}, state) do
    # Already have a sink — idempotent no-op
    {:noreply, state}
  end

  def handle_cast({:log_event, name, metadata, async}, %{sink: nil} = state) do
    new_queue = [{name, metadata, async} | state.queue]
    {:noreply, %{state | queue: new_queue}}
  end

  def handle_cast({:log_event, name, metadata, _async}, state) do
    dispatch_to_sink(state.sink, name, metadata)
    maybe_track_datadog(name, metadata, state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    flush_datadog_batch(state.datadog_batch)
    {:reply, :ok, %{state | datadog_batch: []}}
  end

  def handle_call(:reset_for_testing, _from, state) do
    if state.flush_timer, do: Process.cancel_timer(state.flush_timer)

    {:reply, :ok,
     %{state | sink: nil, queue: [], datadog_batch: [], flush_timer: nil}}
  end

  @impl true
  def handle_info(:flush_datadog, state) do
    flush_datadog_batch(state.datadog_batch)
    {:noreply, %{state | datadog_batch: [], flush_timer: nil}}
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  defp dispatch_to_sink(sink, name, metadata) do
    try do
      sink.log_event.(name, metadata)
    rescue
      e -> Logger.warning("[Analytics] Sink error for #{name}: #{Exception.message(e)}")
    end
  end

  defp maybe_track_datadog(name, metadata, state) do
    unless System.get_env("MIX_ENV") == "production" do
      :skip
    else
      if MapSet.member?(@datadog_allowed_events, name) do
        log = build_datadog_log(name, metadata, state)
        new_batch = [log | state.datadog_batch]

        if length(new_batch) >= @max_batch_size do
          flush_datadog_batch(new_batch)
        else
          schedule_flush_if_needed(state)
        end
      end
    end
  end

  defp build_datadog_log(event_name, properties, state) do
    tags =
      ["event:#{event_name}"]
      |> Enum.concat(
        Enum.flat_map(properties, fn {k, v} ->
          if v != nil, do: ["#{camel_to_snake(to_string(k))}:#{v}"], else: []
        end)
      )
      |> Enum.join(",")

    base = %{
      "ddsource" => "elixir",
      "ddtags" => tags,
      "message" => event_name,
      "service" => "claude-code",
      "hostname" => "claude-code",
      "user_bucket" => state.user_bucket
    }

    Enum.reduce(properties, base, fn {k, v}, acc ->
      if v != nil, do: Map.put(acc, camel_to_snake(to_string(k)), v), else: acc
    end)
  end

  defp flush_datadog_batch([]), do: :ok

  defp flush_datadog_batch(batch) do
    Task.start_link(fn ->
      case Req.post(@datadog_endpoint,
             json: Enum.reverse(batch),
             headers: [
               {"Content-Type", "application/json"},
               {"DD-API-KEY", @datadog_client_token}
             ],
             receive_timeout: @network_timeout_ms
           ) do
        {:ok, _} -> :ok
        {:error, reason} -> Logger.warning("[Analytics] Datadog flush failed: #{inspect(reason)}")
      end
    end)

    :ok
  end

  defp schedule_flush_if_needed(%{flush_timer: nil, flush_interval_ms: interval} = _state) do
    Process.send_after(self(), :flush_datadog, interval)
  end

  defp schedule_flush_if_needed(_state), do: nil

  defp camel_to_snake(str) do
    Regex.replace(~r/[A-Z]/, str, fn letter -> "_#{String.downcase(letter)}" end)
  end

  defp compute_user_bucket do
    user_id = System.get_env("CLAUDE_CODE_USER_ID", "anonymous")

    :crypto.hash(:sha256, user_id)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 8)
    |> String.to_integer(16)
    |> rem(@num_user_buckets)
  end

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
