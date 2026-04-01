defmodule ClaudeCode.Utils.Telemetry.BigQueryExporter do
  @moduledoc """
  Metrics exporter that posts to the internal BigQuery ingest endpoint.

  Ported from: src/utils/telemetry/bigqueryExporter.ts

  Attaches to the `:telemetry` pipeline as a handler for
  `[:claude_code, :metrics, :export]` events.  The payload must match:

      %{
        metrics: [
          %{
            name: String.t(),
            description: String.t() | nil,
            unit: String.t() | nil,
            data_points: [
              %{
                attributes: %{String.t() => String.t()},
                value: number(),
                timestamp: String.t()   # ISO-8601
              }
            ]
          }
        ],
        resource_attributes: %{String.t() => String.t()}
      }

  The exporter is enabled for:
  1. API customers (excluding Claude.ai subscribers / Bedrock / Vertex)
  2. Claude for Enterprise (C4E) users
  3. Claude for Teams users

  Aggregation temporality is always DELTA.
  """

  require Logger

  @default_endpoint "https://api.anthropic.com/api/claude_code/metrics"
  @default_timeout_ms 5_000

  # ── Telemetry handler registration ────────────────────────────────────

  @doc """
  Attach the BigQuery exporter as a `:telemetry` handler.

  Call this once during application startup when `bigquery_metrics_enabled?/0`
  returns `true`.
  """
  @spec attach() :: :ok | {:error, :already_attached}
  def attach do
    :telemetry.attach(
      "claude-code-bigquery-exporter",
      [:claude_code, :metrics, :export],
      &__MODULE__.handle_export/4,
      nil
    )
  end

  @doc false
  @spec handle_export(list(), map(), map(), term()) :: :ok
  def handle_export(
        [:claude_code, :metrics, :export],
        _measurements,
        %{payload: payload} = _metadata,
        _config
      ) do
    if bigquery_metrics_enabled?() and trust_established?() do
      spawn(fn -> export(payload) end)
    end

    :ok
  end

  def handle_export(_event, _measurements, _metadata, _config), do: :ok

  # ── Export logic ───────────────────────────────────────────────────────

  @doc """
  Directly export a metrics payload to the BigQuery ingest endpoint.

  Returns `:ok` on success, `{:error, reason}` on failure.
  """
  @spec export(map()) :: :ok | {:error, term()}
  def export(payload) do
    endpoint = build_endpoint()
    headers = build_headers()
    body = Jason.encode!(payload)
    timeout = @default_timeout_ms

    case do_post(endpoint, headers, body, timeout) do
      {:ok, _status, _body} ->
        Logger.debug("BigQuery metrics exported successfully")
        :ok

      {:error, reason} ->
        Logger.warning("BigQuery metrics export failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Determine whether BigQuery metrics should be exported for the current user.

  Mirrors the `isBigQueryMetricsEnabled` function from the TypeScript source.
  """
  @spec bigquery_metrics_enabled?() :: boolean()
  def bigquery_metrics_enabled? do
    subscription_type = System.get_env("CLAUDE_CODE_SUBSCRIPTION_TYPE")
    is_claude_ai = System.get_env("CLAUDE_CODE_IS_CLAUDE_AI_SUBSCRIBER") == "true"
    is_1p_api = System.get_env("CLAUDE_CODE_IS_1P_API_CUSTOMER") == "true"

    is_c4e_or_team =
      is_claude_ai and subscription_type in ["enterprise", "team"]

    is_1p_api or is_c4e_or_team
  end

  @doc """
  Transform an OTel-style `ResourceMetrics` map into the internal BigQuery
  ingest payload format.

  The input map is expected to have the shape produced by
  `TelemetryMetrics` or similar adapters:

      %{
        resource: %{attributes: map()},
        scope_metrics: [
          %{
            metrics: [
              %{
                descriptor: %{name: ..., description: ..., unit: ...},
                data_points: [%{attributes: map(), value: number(), end_time: ...}]
              }
            ]
          }
        ]
      }
  """
  @spec transform_metrics(map()) :: map()
  def transform_metrics(resource_metrics) do
    attrs = get_in(resource_metrics, [:resource, :attributes]) || %{}

    resource_attributes = %{
      "service.name" => Map.get(attrs, "service.name", "claude-code"),
      "service.version" => Map.get(attrs, "service.version", "unknown"),
      "os.type" => Map.get(attrs, "os.type", "unknown"),
      "os.version" => Map.get(attrs, "os.version", "unknown"),
      "host.arch" => Map.get(attrs, "host.arch", "unknown"),
      "aggregation.temporality" => "delta"
    }

    resource_attributes =
      case Map.get(attrs, "wsl.version") do
        nil -> resource_attributes
        v -> Map.put(resource_attributes, "wsl.version", v)
      end

    resource_attributes =
      if System.get_env("CLAUDE_CODE_IS_CLAUDE_AI_SUBSCRIBER") == "true" do
        ra =
          Map.put(resource_attributes, "user.customer_type", "claude_ai")

        case System.get_env("CLAUDE_CODE_SUBSCRIPTION_TYPE") do
          nil -> ra
          st -> Map.put(ra, "user.subscription_type", st)
        end
      else
        Map.put(resource_attributes, "user.customer_type", "api")
      end

    metrics =
      (resource_metrics[:scope_metrics] || [])
      |> Enum.flat_map(fn scope -> scope[:metrics] || [] end)
      |> Enum.map(&transform_metric/1)

    %{resource_attributes: resource_attributes, metrics: metrics}
  end

  # ── Private helpers ────────────────────────────────────────────────────

  @spec build_endpoint() :: String.t()
  defp build_endpoint do
    if System.get_env("USER_TYPE") == "ant" do
      base = System.get_env("ANT_CLAUDE_CODE_METRICS_ENDPOINT", "")
      "#{base}/api/claude_code/metrics"
    else
      @default_endpoint
    end
  end

  @spec build_headers() :: [{String.t(), String.t()}]
  defp build_headers do
    api_key = System.get_env("ANTHROPIC_API_KEY", "")

    [
      {"Content-Type", "application/json"},
      {"User-Agent", "claude-code-elixir"},
      {"x-api-key", api_key}
    ]
  end

  @spec do_post(String.t(), list(), String.t(), non_neg_integer()) ::
          {:ok, integer(), String.t()} | {:error, term()}
  defp do_post(url, headers, body, timeout_ms) do
    url_charlist = to_charlist(url)

    http_headers =
      Enum.map(headers, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)

    options = [{:timeout, timeout_ms}, {:connect_timeout, timeout_ms}]

    case :httpc.request(
           :post,
           {url_charlist, http_headers, ~c"application/json", body},
           options,
           []
         ) do
      {:ok, {{_proto, status, _phrase}, _resp_headers, resp_body}} ->
        {:ok, status, to_string(resp_body)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec trust_established?() :: boolean()
  defp trust_established? do
    # In interactive mode we skip export until the user has seen the trust
    # dialog (mirrors `checkHasTrustDialogAccepted` in the TS source).
    # Here we use an env var set by the session boot sequence.
    System.get_env("CLAUDE_CODE_TRUST_ACCEPTED") == "true" or
      System.get_env("CLAUDE_CODE_NON_INTERACTIVE") == "true"
  end

  @spec transform_metric(map()) :: map()
  defp transform_metric(metric) do
    descriptor = metric[:descriptor] || %{}

    data_points =
      (metric[:data_points] || [])
      |> Enum.filter(fn dp -> is_number(dp[:value]) end)
      |> Enum.map(&transform_data_point/1)

    %{
      name: descriptor[:name] || "unknown",
      description: descriptor[:description],
      unit: descriptor[:unit],
      data_points: data_points
    }
  end

  @spec transform_data_point(map()) :: map()
  defp transform_data_point(dp) do
    attributes =
      (dp[:attributes] || %{})
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)
      |> Map.new()

    timestamp =
      case dp[:end_time] || dp[:start_time] do
        nil ->
          DateTime.utc_now() |> DateTime.to_iso8601()

        {seconds, nanos} ->
          ms = seconds * 1000 + div(nanos, 1_000_000)
          DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601()

        iso when is_binary(iso) ->
          iso
      end

    %{
      attributes: attributes,
      value: dp[:value],
      timestamp: timestamp
    }
  end
end
