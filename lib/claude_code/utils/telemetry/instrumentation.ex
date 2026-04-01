defmodule ClaudeCode.Utils.Telemetry.Instrumentation do
  @moduledoc """
  Telemetry bootstrap and lifecycle management.

  Ported from: src/utils/telemetry/instrumentation.ts

  Responsible for:
  - Reading OTEL_* environment variables (including ANT_ aliases)
  - Deciding which exporters are active
  - Registering `:telemetry` handlers for metrics / logs / traces
  - Graceful shutdown (flush pending events within a configurable timeout)

  ## Elixir vs TypeScript differences

  The TypeScript source uses the OpenTelemetry JS SDK
  (`BasicTracerProvider`, `MeterProvider`, `LoggerProvider`, …).  Elixir's
  idiomatic approach is the `:telemetry` + `TelemetryMetrics` stack, which
  we adopt here.  The "exporter" abstraction from the TS source maps to
  `:telemetry` handlers attached at startup.

  `initialize_telemetry/0` returns `:ok` or `{:error, reason}`.
  External callers should await the returned value before serving traffic.
  """

  require Logger

  alias ClaudeCode.Utils.Telemetry.BigQueryExporter
  alias ClaudeCode.Utils.Telemetry.Events
  alias ClaudeCode.Utils.Telemetry.PerfettoTracing

  @default_metrics_export_interval_ms 60_000
  @default_logs_export_interval_ms 5_000
  @default_traces_export_interval_ms 5_000

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Bootstrap environment variables before any telemetry is initialised.

  For `ant` users the `ANT_OTEL_*` build-time variables are copied to the
  standard `OTEL_*` names so that the rest of the pipeline sees them.

  Also ensures the default metrics temporality is `delta`.
  """
  @spec bootstrap_telemetry() :: :ok
  def bootstrap_telemetry do
    if System.get_env("USER_TYPE") == "ant" do
      maybe_copy_env("ANT_OTEL_METRICS_EXPORTER", "OTEL_METRICS_EXPORTER")
      maybe_copy_env("ANT_OTEL_LOGS_EXPORTER", "OTEL_LOGS_EXPORTER")
      maybe_copy_env("ANT_OTEL_TRACES_EXPORTER", "OTEL_TRACES_EXPORTER")
      maybe_copy_env("ANT_OTEL_EXPORTER_OTLP_PROTOCOL", "OTEL_EXPORTER_OTLP_PROTOCOL")
      maybe_copy_env("ANT_OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_ENDPOINT")
      maybe_copy_env("ANT_OTEL_EXPORTER_OTLP_HEADERS", "OTEL_EXPORTER_OTLP_HEADERS")
    end

    unless System.get_env("OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE") do
      System.put_env("OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE", "delta")
    end

    :ok
  end

  @doc """
  Parse a comma-separated exporter type string into a list of non-empty,
  non-"none" type atoms/strings.

  Mirrors `parseExporterTypes` in the TypeScript source.
  """
  @spec parse_exporter_types(String.t() | nil) :: [String.t()]
  def parse_exporter_types(nil), do: []

  def parse_exporter_types(value) do
    value
    |> String.trim()
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(&1 != "" and &1 != "none"))
  end

  @doc """
  Return `true` when `CLAUDE_CODE_ENABLE_TELEMETRY` is truthy.
  """
  @spec telemetry_enabled?() :: boolean()
  def telemetry_enabled? do
    System.get_env("CLAUDE_CODE_ENABLE_TELEMETRY") in ["1", "true", "yes"]
  end

  @doc """
  Initialise all telemetry providers.

  1. Calls `bootstrap_telemetry/0`.
  2. Initialises Perfetto tracing.
  3. Initialises the events ETS table for `Events.log_otel_event/2`.
  4. Attaches the BigQuery metrics exporter when `isBigQueryMetricsEnabled`.
  5. Registers `:telemetry` handlers for console exporters if configured.

  Returns `:ok`.
  """
  @spec initialize_telemetry() :: :ok
  def initialize_telemetry do
    bootstrap_telemetry()
    Events.ensure_table()
    PerfettoTracing.initialize()

    if BigQueryExporter.bigquery_metrics_enabled?() do
      case BigQueryExporter.attach() do
        :ok ->
          Logger.debug("[telemetry] BigQuery metrics exporter attached")

        {:error, :already_attached} ->
          :ok
      end
    end

    if telemetry_enabled?() do
      attach_console_exporters()
    end

    :ok
  end

  @doc """
  Flush all pending telemetry within a configurable timeout.

  Mirrors `flushTelemetry` from the TypeScript source.  Currently a no-op
  because Elixir `:telemetry` handlers are synchronous; any async
  background tasks spawned by handlers should be awaited via their own
  shutdown mechanisms.
  """
  @spec flush_telemetry() :: :ok
  def flush_telemetry do
    timeout_ms =
      case Integer.parse(System.get_env("CLAUDE_CODE_OTEL_FLUSH_TIMEOUT_MS", "5000")) do
        {n, ""} -> n
        _ -> 5000
      end

    # Write any pending Perfetto trace
    if PerfettoTracing.enabled?() do
      task = Task.async(fn -> PerfettoTracing.write_trace() end)

      case Task.yield(task, timeout_ms) || Task.shutdown(task) do
        {:ok, _} ->
          Logger.debug("[telemetry] Perfetto trace flushed")

        nil ->
          Logger.warning("[telemetry] Perfetto flush timed out after #{timeout_ms}ms")
      end
    end

    :ok
  end

  @doc """
  Shutdown telemetry — flush and then detach all handlers.

  `timeout_ms` defaults to `CLAUDE_CODE_OTEL_SHUTDOWN_TIMEOUT_MS` or 2000 ms.
  """
  @spec shutdown_telemetry() :: :ok
  def shutdown_telemetry do
    timeout_ms =
      case Integer.parse(System.get_env("CLAUDE_CODE_OTEL_SHUTDOWN_TIMEOUT_MS", "2000")) do
        {n, ""} -> n
        _ -> 2000
      end

    task = Task.async(fn -> do_shutdown() end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task) do
      {:ok, :ok} ->
        :ok

      nil ->
        Logger.warning("[telemetry] Telemetry shutdown timed out after #{timeout_ms}ms")
        :ok
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────

  @spec maybe_copy_env(String.t(), String.t()) :: :ok
  defp maybe_copy_env(src_key, dst_key) do
    case System.get_env(src_key) do
      nil -> :ok
      value -> System.put_env(dst_key, value)
    end
  end

  @spec attach_console_exporters() :: :ok
  defp attach_console_exporters do
    metrics_types = parse_exporter_types(System.get_env("OTEL_METRICS_EXPORTER"))
    logs_types = parse_exporter_types(System.get_env("OTEL_LOGS_EXPORTER"))

    if "console" in metrics_types do
      export_interval =
        case Integer.parse(System.get_env("OTEL_METRIC_EXPORT_INTERVAL", "")) do
          {n, ""} -> n
          _ -> @default_metrics_export_interval_ms
        end

      attach_console_metrics_handler(export_interval)
    end

    if "console" in logs_types do
      export_interval =
        case Integer.parse(System.get_env("OTEL_LOGS_EXPORT_INTERVAL", "")) do
          {n, ""} -> n
          _ -> @default_logs_export_interval_ms
        end

      attach_console_logs_handler(export_interval)
    end

    :ok
  end

  @spec attach_console_metrics_handler(non_neg_integer()) :: :ok
  defp attach_console_metrics_handler(interval_ms) do
    :telemetry.attach(
      "claude-code-console-metrics",
      [:claude_code, :metrics, :export],
      fn _event, measurements, metadata, _config ->
        IO.puts("\n=== [Console Metrics] ===")
        IO.inspect(%{measurements: measurements, metadata: metadata})
        IO.puts("========================\n")
      end,
      nil
    )

    # Schedule periodic flush trigger
    spawn(fn ->
      Stream.interval(interval_ms)
      |> Stream.each(fn _ ->
        :telemetry.execute(
          [:claude_code, :metrics, :export],
          %{count: 0},
          %{payload: %{metrics: [], resource_attributes: %{}}}
        )
      end)
      |> Stream.run()
    end)

    :ok
  end

  @spec attach_console_logs_handler(non_neg_integer()) :: :ok
  defp attach_console_logs_handler(_interval_ms) do
    :telemetry.attach(
      "claude-code-console-logs",
      [:claude_code, :event],
      fn _event, measurements, %{event_name: name, attributes: attrs}, _config ->
        IO.puts("[OTel Event] #{name} #{inspect(attrs)} #{inspect(measurements)}")
      end,
      nil
    )

    :ok
  end

  @spec do_shutdown() :: :ok
  defp do_shutdown do
    flush_telemetry()

    :telemetry.detach("claude-code-bigquery-exporter")
    :telemetry.detach("claude-code-console-metrics")
    :telemetry.detach("claude-code-console-logs")

    :ok
  rescue
    _ -> :ok
  end
end
