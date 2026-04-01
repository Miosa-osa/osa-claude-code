defmodule ClaudeCode.Utils.Telemetry.Events do
  @moduledoc """
  OTel-style event logging using Elixir's `:telemetry` library.

  Ported from: src/utils/telemetry/events.ts

  Every call to `log_otel_event/2` emits a `:telemetry` event named
  `[:claude_code, :event]` carrying the event name and metadata as
  measurements / metadata maps, mirroring the TypeScript implementation's
  `eventLogger.emit/1` call.

  The `:telemetry` library replaces OpenTelemetry's Logger API here.
  External observability tooling (e.g. `telemetry_metrics`, Prometheus
  exporters, Honeycomb bridges) attaches handlers at the app boundary.
  """

  # Agent-level sequence counter stored in ETS for lock-free atomicity.
  # Monotonically increasing — used to order events within a session.
  @ets_table :claude_code_event_sequence

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return the content unchanged when user-prompt logging is enabled, or
  replace it with the string `"<REDACTED>"`.

  Mirrors `redactIfDisabled` in the TypeScript source.
  """
  @spec redact_if_disabled(String.t()) :: String.t()
  def redact_if_disabled(content) do
    if user_prompt_logging_enabled?() do
      content
    else
      "<REDACTED>"
    end
  end

  @doc """
  Emit a named event via `:telemetry`.

  `metadata` values must be strings or `nil`; `nil`-valued keys are dropped
  before emission, matching the TypeScript `undefined` filter.

  The event is silently dropped when:
  - telemetry has not been initialised (no ETS table)
  - `MIX_ENV=test` and the override env var is not set
  """
  @spec log_otel_event(String.t(), map()) :: :ok
  def log_otel_event(event_name, metadata \\ %{}) do
    if Mix.env() == :test and not test_telemetry_enabled?() do
      :ok
    else
      sequence = next_sequence()

      base_attrs = %{
        "event.name" => event_name,
        "event.timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "event.sequence" => sequence
      }

      workspace_attrs =
        case System.get_env("CLAUDE_CODE_WORKSPACE_HOST_PATHS") do
          nil ->
            %{}

          paths ->
            %{"workspace.host_paths" => String.split(paths, "|")}
        end

      filtered_meta =
        metadata
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new(fn {k, v} -> {to_string(k), v} end)

      attrs = Map.merge(base_attrs, Map.merge(workspace_attrs, filtered_meta))

      :telemetry.execute(
        [:claude_code, :event],
        %{sequence: sequence},
        %{event_name: "claude_code.#{event_name}", attributes: attrs}
      )

      :ok
    end
  end

  # ── ETS helpers ────────────────────────────────────────────────────────

  @doc false
  @spec ensure_table() :: :ok
  def ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])
        :ets.insert(@ets_table, {:sequence, 0})
        :ok

      _ ->
        :ok
    end
  end

  @spec next_sequence() :: non_neg_integer()
  defp next_sequence do
    case :ets.whereis(@ets_table) do
      :undefined ->
        0

      _ ->
        :ets.update_counter(@ets_table, :sequence, {2, 1})
    end
  end

  # ── Environment helpers ────────────────────────────────────────────────

  @spec user_prompt_logging_enabled?() :: boolean()
  defp user_prompt_logging_enabled? do
    System.get_env("OTEL_LOG_USER_PROMPTS") in ["1", "true", "yes"]
  end

  @spec test_telemetry_enabled?() :: boolean()
  defp test_telemetry_enabled? do
    System.get_env("CLAUDE_CODE_TEST_TELEMETRY") in ["1", "true", "yes"]
  end
end
