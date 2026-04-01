defmodule ClaudeCode.Bridge.PollConfig do
  @moduledoc """
  Bridge poll interval configuration.

  Ported from: src/bridge/pollConfig.ts and src/bridge/pollConfigDefaults.ts

  Fetches the bridge poll interval config from GrowthBook with a 5-minute
  refresh window. Validates the served JSON against the schema; falls back
  to defaults if the flag is absent, malformed, or partially-specified.

  Shared by the standalone bridge (`BridgeMain`) and the REPL bridge so ops
  can tune both poll rates fleet-wide with a single GrowthBook config push.
  """

  @type t :: %{
          poll_interval_ms_not_at_capacity: pos_integer(),
          poll_interval_ms_at_capacity: non_neg_integer(),
          non_exclusive_heartbeat_interval_ms: non_neg_integer(),
          multisession_poll_interval_ms_not_at_capacity: pos_integer(),
          multisession_poll_interval_ms_partial_capacity: pos_integer(),
          multisession_poll_interval_ms_at_capacity: non_neg_integer(),
          reclaim_older_than_ms: pos_integer(),
          session_keepalive_interval_v2_ms: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Defaults
  # ---------------------------------------------------------------------------

  @poll_not_at_capacity_ms 2_000
  @poll_at_capacity_ms 600_000

  @doc "Default poll interval configuration."
  @spec default() :: t()
  def default do
    %{
      poll_interval_ms_not_at_capacity: @poll_not_at_capacity_ms,
      poll_interval_ms_at_capacity: @poll_at_capacity_ms,
      # 0 = disabled. When > 0, at-capacity loops send per-work-item
      # heartbeats at this interval.
      non_exclusive_heartbeat_interval_ms: 0,
      multisession_poll_interval_ms_not_at_capacity: @poll_not_at_capacity_ms,
      multisession_poll_interval_ms_partial_capacity: @poll_not_at_capacity_ms,
      multisession_poll_interval_ms_at_capacity: @poll_at_capacity_ms,
      reclaim_older_than_ms: 5_000,
      # 0 = disabled. 2 min default.
      session_keepalive_interval_v2_ms: 120_000
    }
  end

  # ---------------------------------------------------------------------------
  # Live config (GrowthBook-backed)
  # ---------------------------------------------------------------------------

  @doc """
  Fetch the bridge poll interval config from GrowthBook.

  Uses a 5-minute refresh window. Falls back to `default/0` if the flag is
  absent, malformed, or fails validation.
  """
  @spec get() :: t()
  def get do
    raw =
      ClaudeCode.GrowthBook.get_feature_value_with_refresh(
        "tengu_bridge_poll_interval_config",
        default(),
        5 * 60 * 1_000
      )

    case validate(raw) do
      {:ok, config} -> config
      {:error, _} -> default()
    end
  end

  # ---------------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------------

  @doc "Validate a raw config map. Returns `{:ok, t()}` or `{:error, reason}`."
  @spec validate(any()) :: {:ok, t()} | {:error, String.t()}
  def validate(raw) when is_map(raw) do
    d = default()

    with {:ok, not_at_cap} <- validate_min(raw, "poll_interval_ms_not_at_capacity", 100, d),
         {:ok, at_cap} <- validate_zero_or_min(raw, "poll_interval_ms_at_capacity", 100, d),
         {:ok, hb} <- validate_min(raw, "non_exclusive_heartbeat_interval_ms", 0, d),
         {:ok, ms_not} <- validate_min(raw, "multisession_poll_interval_ms_not_at_capacity", 100, d),
         {:ok, ms_partial} <- validate_min(raw, "multisession_poll_interval_ms_partial_capacity", 100, d),
         {:ok, ms_at} <- validate_zero_or_min(raw, "multisession_poll_interval_ms_at_capacity", 100, d),
         {:ok, reclaim} <- validate_min(raw, "reclaim_older_than_ms", 1, d),
         {:ok, keepalive} <- validate_min(raw, "session_keepalive_interval_v2_ms", 0, d) do
      config = %{
        poll_interval_ms_not_at_capacity: not_at_cap,
        poll_interval_ms_at_capacity: at_cap,
        non_exclusive_heartbeat_interval_ms: hb,
        multisession_poll_interval_ms_not_at_capacity: ms_not,
        multisession_poll_interval_ms_partial_capacity: ms_partial,
        multisession_poll_interval_ms_at_capacity: ms_at,
        reclaim_older_than_ms: reclaim,
        session_keepalive_interval_v2_ms: keepalive
      }

      # Liveness constraint: at least one at-capacity mechanism must be active
      cond do
        hb <= 0 and at_cap <= 0 ->
          {:error, "at-capacity liveness requires heartbeat > 0 or poll_at_capacity > 0"}

        hb <= 0 and ms_at <= 0 ->
          {:error,
           "multisession at-capacity liveness requires heartbeat > 0 or multisession_poll_at_capacity > 0"}

        true ->
          {:ok, config}
      end
    end
  end

  def validate(_), do: {:error, "not a map"}

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp validate_min(raw, key, min_val, defaults) do
    val = Map.get(raw, key) || Map.get(raw, String.to_atom(key)) || defaults[String.to_atom(key)]

    case val do
      v when is_integer(v) and v >= min_val -> {:ok, v}
      _ -> {:error, "#{key} must be integer >= #{min_val}"}
    end
  end

  # 0 is allowed (disabled), otherwise >= min_val
  defp validate_zero_or_min(raw, key, min_val, defaults) do
    val = Map.get(raw, key) || Map.get(raw, String.to_atom(key)) || defaults[String.to_atom(key)]

    case val do
      v when is_integer(v) and v == 0 -> {:ok, 0}
      v when is_integer(v) and v >= min_val -> {:ok, v}
      _ -> {:error, "#{key} must be 0 (disabled) or >= #{min_val}"}
    end
  end
end
