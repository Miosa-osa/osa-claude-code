defmodule ClaudeCode.Services.ClaudeAiLimits do
  @moduledoc """
  Claude.ai subscription quota tracking and rate-limit state management.

  Extracts and tracks quota status from API response headers (or errors) for
  Claude.ai subscribers. Emits status-change events to registered listeners
  whenever the quota state transitions.

  ## Quota status values

  - `:allowed` — usage is within limits
  - `:allowed_warning` — approaching a limit (early warning)
  - `:rejected` — limit exceeded; further requests will fail

  ## Rate limit types

  | Atom | Description |
  |------|-------------|
  | `:five_hour` | Per-session / 5-hour window |
  | `:seven_day` | Weekly aggregate |
  | `:seven_day_opus` | Opus-model weekly |
  | `:seven_day_sonnet` | Sonnet-model weekly |
  | `:overage` | Extra-usage (overage) window |

  ## Architecture

  State lives in a named ETS table so it can be read from any process without
  going through a GenServer. The `emit_status_change/1` function updates the
  ETS table atomically and then fans out to all registered listener functions.

  Listeners are registered as zero-arity function references and stored in a
  separate ETS set. They are invoked synchronously from the process that calls
  `emit_status_change/1`.

  Ported from: src/services/claudeAiLimits.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Constants ─────────────────────────────────────────────────────────────

  @ets_state :claude_ai_limits_state
  @ets_listeners :claude_ai_limits_listeners

  # Early warning thresholds (mirrors TS EARLY_WARNING_CONFIGS)
  @early_warning_configs [
    %{
      rate_limit_type: :five_hour,
      claim_abbrev: "5h",
      window_seconds: 5 * 60 * 60,
      thresholds: [%{utilization: 0.9, time_pct: 0.72}]
    },
    %{
      rate_limit_type: :seven_day,
      claim_abbrev: "7d",
      window_seconds: 7 * 24 * 60 * 60,
      thresholds: [
        %{utilization: 0.75, time_pct: 0.60},
        %{utilization: 0.50, time_pct: 0.35},
        %{utilization: 0.25, time_pct: 0.15}
      ]
    }
  ]

  # Maps claim abbreviations to rate limit types for header-based detection
  @early_warning_claim_map %{
    "5h" => :five_hour,
    "7d" => :seven_day,
    "overage" => :overage
  }

  @rate_limit_display_names %{
    five_hour: "session limit",
    seven_day: "weekly limit",
    seven_day_opus: "Opus limit",
    seven_day_sonnet: "Sonnet limit",
    overage: "extra usage limit"
  }

  # ── Types ─────────────────────────────────────────────────────────────────

  @type quota_status :: :allowed | :allowed_warning | :rejected

  @type rate_limit_type ::
          :five_hour
          | :seven_day
          | :seven_day_opus
          | :seven_day_sonnet
          | :overage

  @type overage_disabled_reason ::
          :overage_not_provisioned
          | :org_level_disabled
          | :org_level_disabled_until
          | :out_of_credits
          | :seat_tier_level_disabled
          | :member_level_disabled
          | :seat_tier_zero_credit_limit
          | :group_zero_credit_limit
          | :member_zero_credit_limit
          | :org_service_level_disabled
          | :org_service_zero_credit_limit
          | :no_limits_configured
          | :unknown

  @type limits :: %{
          required(:status) => quota_status(),
          required(:unified_rate_limit_fallback_available) => boolean(),
          optional(:resets_at) => number() | nil,
          optional(:rate_limit_type) => rate_limit_type() | nil,
          optional(:utilization) => number() | nil,
          optional(:overage_status) => quota_status() | nil,
          optional(:overage_resets_at) => number() | nil,
          optional(:overage_disabled_reason) => overage_disabled_reason() | nil,
          optional(:is_using_overage) => boolean(),
          optional(:surpassed_threshold) => number() | nil
        }

  @type raw_window_utilization :: %{
          required(:utilization) => number(),
          required(:resets_at) => number()
        }

  @type raw_utilization :: %{
          optional(:five_hour) => raw_window_utilization(),
          optional(:seven_day) => raw_window_utilization()
        }

  @default_limits %{
    status: :allowed,
    unified_rate_limit_fallback_available: false,
    is_using_overage: false
  }

  # ── ETS helpers ──────────────────────────────────────────────────────────

  defp ensure_ets do
    for table <- [@ets_state, @ets_listeners] do
      if :ets.whereis(table) == :undefined do
        :ets.new(table, [:named_table, :public, :set])
      end
    end

    :ok
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Return the current quota limits snapshot.
  """
  @spec current_limits() :: limits()
  def current_limits do
    ensure_ets()

    case :ets.lookup(@ets_state, :limits) do
      [{:limits, l}] -> l
      [] -> @default_limits
    end
  end

  @doc """
  Return the most recent raw per-window utilization from API headers.
  """
  @spec raw_utilization() :: raw_utilization()
  def raw_utilization do
    ensure_ets()

    case :ets.lookup(@ets_state, :raw_utilization) do
      [{:raw_utilization, u}] -> u
      [] -> %{}
    end
  end

  @doc """
  Register a listener function to be called on every status change.

  `listener` is called with the new `limits()` map as a single argument.
  Returns a reference that can be passed to `remove_listener/1`.
  """
  @spec add_listener(listener :: (limits() -> any())) :: reference()
  def add_listener(listener) when is_function(listener, 1) do
    ensure_ets()
    ref = make_ref()
    :ets.insert(@ets_listeners, {ref, listener})
    ref
  end

  @doc """
  Remove a previously registered listener.
  """
  @spec remove_listener(ref :: reference()) :: :ok
  def remove_listener(ref) do
    ensure_ets()
    :ets.delete(@ets_listeners, ref)
    :ok
  end

  @doc """
  Emit a status-change event: update ETS state and notify all listeners.
  """
  @spec emit_status_change(new_limits :: limits()) :: :ok
  def emit_status_change(new_limits) do
    ensure_ets()
    :ets.insert(@ets_state, {:limits, new_limits})

    hours_till_reset =
      if resets_at = new_limits[:resets_at] do
        round((resets_at - System.os_time(:second)) / 3600)
      else
        0
      end

    Analytics.log_event("tengu_claudeai_limits_status_changed", %{
      status: to_string(new_limits.status),
      unified_rate_limit_fallback_available: new_limits.unified_rate_limit_fallback_available,
      hours_till_reset: hours_till_reset
    })

    listeners = :ets.tab2list(@ets_listeners)
    Enum.each(listeners, fn {_ref, f} ->
      try do
        f.(new_limits)
      rescue
        e -> Logger.warning("[ClaudeAiLimits] Listener error: #{Exception.message(e)}")
      end
    end)

    :ok
  end

  @doc """
  Human-readable display name for a rate limit type.
  """
  @spec rate_limit_display_name(type :: rate_limit_type()) :: String.t()
  def rate_limit_display_name(type) do
    Map.get(@rate_limit_display_names, type, to_string(type))
  end

  @doc """
  Make a minimal quota-check API call and update the limits state.

  No-op when:
  - The process is non-interactive (`-p` mode) — the real query will update
    limits from its own response headers
  - The user is not a Claude.ai subscriber and mock limits are not active
  - Non-essential traffic is restricted (`CLAUDE_CODE_ESSENTIAL_TRAFFIC_ONLY`)
  """
  @spec check_quota_status() :: :ok
  def check_quota_status do
    cond do
      essential_traffic_only?() ->
        :ok

      not should_process_rate_limits?() ->
        :ok

      non_interactive_session?() ->
        :ok

      true ->
        do_check_quota_status()
    end
  end

  @doc """
  Extract and apply quota status from API response headers.

  Idempotent: if the extracted limits are equal to the current limits the
  listeners are NOT notified (no spurious re-renders).
  """
  @spec extract_quota_status_from_headers(headers :: map()) :: :ok
  def extract_quota_status_from_headers(headers) when is_map(headers) do
    if should_process_rate_limits?() do
      processed_headers = process_rate_limit_headers(headers)
      new_raw = extract_raw_utilization(processed_headers)

      ensure_ets()
      :ets.insert(@ets_state, {:raw_utilization, new_raw})

      new_limits = compute_new_limits_from_headers(processed_headers)
      cache_extra_usage_disabled_reason(processed_headers)

      if new_limits != current_limits() do
        emit_status_change(new_limits)
      end
    else
      # Clear any stale rate limit state
      ensure_ets()
      :ets.insert(@ets_state, {:raw_utilization, %{}})
      cur = current_limits()

      if cur.status != :allowed or Map.has_key?(cur, :resets_at) do
        emit_status_change(@default_limits)
      end
    end

    :ok
  end

  @doc """
  Extract and apply quota status from a 429 API error.
  """
  @spec extract_quota_status_from_error(error :: map()) :: :ok
  def extract_quota_status_from_error(%{status: 429} = error) do
    if should_process_rate_limits?() do
      try do
        new_limits =
          if headers = error[:headers] do
            processed = process_rate_limit_headers(headers)
            ensure_ets()
            :ets.insert(@ets_state, {:raw_utilization, extract_raw_utilization(processed)})
            cache_extra_usage_disabled_reason(processed)
            limits = compute_new_limits_from_headers(processed)
            %{limits | status: :rejected}
          else
            %{current_limits() | status: :rejected}
          end

        if new_limits != current_limits() do
          emit_status_change(new_limits)
        end
      rescue
        e -> Logger.error("[ClaudeAiLimits] Error processing 429: #{Exception.message(e)}")
      end
    end

    :ok
  end

  def extract_quota_status_from_error(_), do: :ok

  # ── Private — quota check ─────────────────────────────────────────────────

  defp do_check_quota_status do
    check_fn = Application.get_env(:claude_code, :quota_check_fn)

    if is_function(check_fn, 0) do
      try do
        check_fn.()
      rescue
        e -> Logger.debug("[ClaudeAiLimits] Quota check failed: #{Exception.message(e)}")
      end
    else
      Logger.debug("[ClaudeAiLimits] No quota check fn configured")
    end

    :ok
  end

  # ── Private — header parsing ──────────────────────────────────────────────

  defp compute_new_limits_from_headers(headers) do
    status = parse_quota_status(get_header(headers, "anthropic-ratelimit-unified-status"), :allowed)
    resets_at = parse_number(get_header(headers, "anthropic-ratelimit-unified-reset"))
    fallback_available = get_header(headers, "anthropic-ratelimit-unified-fallback") == "available"

    rate_limit_type =
      parse_rate_limit_type(
        get_header(headers, "anthropic-ratelimit-unified-representative-claim")
      )

    overage_status =
      parse_quota_status(
        get_header(headers, "anthropic-ratelimit-unified-overage-status"),
        nil
      )

    overage_resets_at =
      parse_number(get_header(headers, "anthropic-ratelimit-unified-overage-reset"))

    overage_disabled_reason =
      parse_overage_reason(
        get_header(headers, "anthropic-ratelimit-unified-overage-disabled-reason")
      )

    is_using_overage =
      status == :rejected and
        overage_status in [:allowed, :allowed_warning]

    # Check for early warning only when within allowed band
    {final_status, early_warning_extra} =
      if status in [:allowed, :allowed_warning] do
        case get_early_warning_from_headers(headers, fallback_available) do
          nil ->
            {:allowed, %{}}

          ew ->
            {ew.status, Map.drop(ew, [:status, :unified_rate_limit_fallback_available])}
        end
      else
        {status, %{}}
      end

    base = %{
      status: final_status,
      unified_rate_limit_fallback_available: fallback_available,
      is_using_overage: is_using_overage
    }

    base
    |> maybe_put(:resets_at, resets_at)
    |> maybe_put(:rate_limit_type, rate_limit_type)
    |> maybe_put(:overage_status, overage_status)
    |> maybe_put(:overage_resets_at, overage_resets_at)
    |> maybe_put(:overage_disabled_reason, overage_disabled_reason)
    |> Map.merge(early_warning_extra)
  end

  defp get_early_warning_from_headers(headers, fallback_available) do
    # 1. Header-based detection (preferred)
    header_warning = get_header_based_early_warning(headers, fallback_available)

    if header_warning do
      header_warning
    else
      # 2. Time-relative fallback (client-side calculation)
      Enum.find_value(@early_warning_configs, fn config ->
        get_time_relative_early_warning(headers, config, fallback_available)
      end)
    end
  end

  defp get_header_based_early_warning(headers, fallback_available) do
    Enum.find_value(@early_warning_claim_map, fn {claim_abbrev, rate_limit_type} ->
      surpassed =
        get_header(
          headers,
          "anthropic-ratelimit-unified-#{claim_abbrev}-surpassed-threshold"
        )

      if surpassed != nil do
        utilization =
          parse_number(
            get_header(headers, "anthropic-ratelimit-unified-#{claim_abbrev}-utilization")
          )

        resets_at =
          parse_number(
            get_header(headers, "anthropic-ratelimit-unified-#{claim_abbrev}-reset")
          )

        %{
          status: :allowed_warning,
          resets_at: resets_at,
          rate_limit_type: rate_limit_type,
          utilization: utilization,
          unified_rate_limit_fallback_available: fallback_available,
          is_using_overage: false,
          surpassed_threshold: parse_number(surpassed)
        }
      end
    end)
  end

  defp get_time_relative_early_warning(headers, config, fallback_available) do
    %{
      rate_limit_type: rate_limit_type,
      claim_abbrev: claim_abbrev,
      window_seconds: window_seconds,
      thresholds: thresholds
    } = config

    util_str = get_header(headers, "anthropic-ratelimit-unified-#{claim_abbrev}-utilization")
    reset_str = get_header(headers, "anthropic-ratelimit-unified-#{claim_abbrev}-reset")

    if is_nil(util_str) or is_nil(reset_str) do
      nil
    else
      utilization = parse_number(util_str) || 0.0
      resets_at = parse_number(reset_str) || 0.0
      time_progress = compute_time_progress(resets_at, window_seconds)

      should_warn =
        Enum.any?(thresholds, fn t ->
          utilization >= t.utilization and time_progress <= t.time_pct
        end)

      if should_warn do
        %{
          status: :allowed_warning,
          resets_at: resets_at,
          rate_limit_type: rate_limit_type,
          utilization: utilization,
          unified_rate_limit_fallback_available: fallback_available,
          is_using_overage: false
        }
      end
    end
  end

  defp compute_time_progress(resets_at, window_seconds) do
    now = System.os_time(:second)
    window_start = resets_at - window_seconds
    elapsed = now - window_start
    max(0.0, min(1.0, elapsed / window_seconds))
  end

  defp extract_raw_utilization(headers) do
    for {key, abbrev} <- [{"five_hour", "5h"}, {"seven_day", "7d"}],
        util = get_header(headers, "anthropic-ratelimit-unified-#{abbrev}-utilization"),
        reset = get_header(headers, "anthropic-ratelimit-unified-#{abbrev}-reset"),
        into: %{} do
      {String.to_atom(key),
       %{
         utilization: parse_number(util) || 0.0,
         resets_at: parse_number(reset) || 0.0
       }}
    end
  end

  defp cache_extra_usage_disabled_reason(headers) do
    reason = get_header(headers, "anthropic-ratelimit-unified-overage-disabled-reason")

    case Application.get_env(:claude_code, :save_global_config_fn) do
      f when is_function(f, 1) ->
        f.(%{cached_extra_usage_disabled_reason: reason})

      _ ->
        :ok
    end
  end

  # ── Private — header helpers ──────────────────────────────────────────────

  defp get_header(headers, key) when is_map(headers) do
    # Support both atom and string keys, and a Headers struct
    Map.get(headers, key) || Map.get(headers, String.to_atom(key))
  end

  defp parse_number(nil), do: nil
  defp parse_number(v) when is_number(v), do: v

  defp parse_number(v) when is_binary(v) do
    case Float.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_quota_status(nil, default), do: default
  defp parse_quota_status("allowed", _), do: :allowed
  defp parse_quota_status("allowed_warning", _), do: :allowed_warning
  defp parse_quota_status("rejected", _), do: :rejected
  defp parse_quota_status(_, default), do: default

  defp parse_rate_limit_type(nil), do: nil
  defp parse_rate_limit_type("five_hour"), do: :five_hour
  defp parse_rate_limit_type("seven_day"), do: :seven_day
  defp parse_rate_limit_type("seven_day_opus"), do: :seven_day_opus
  defp parse_rate_limit_type("seven_day_sonnet"), do: :seven_day_sonnet
  defp parse_rate_limit_type("overage"), do: :overage
  defp parse_rate_limit_type(_), do: nil

  defp parse_overage_reason(nil), do: nil
  defp parse_overage_reason(r) when is_binary(r), do: String.to_atom(r)
  defp parse_overage_reason(_), do: :unknown

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # ── Private — gate checks ─────────────────────────────────────────────────

  defp should_process_rate_limits? do
    is_subscriber = Application.get_env(:claude_code, :is_claude_ai_subscriber, false)
    ClaudeCode.Services.RateLimitMocking.should_process_mock_limits?() or is_subscriber
  end

  defp process_rate_limit_headers(headers) do
    ClaudeCode.Services.RateLimitMocking.process_rate_limit_headers(headers)
  end

  defp non_interactive_session? do
    Application.get_env(:claude_code, :non_interactive_session, false)
  end

  defp essential_traffic_only? do
    System.get_env("CLAUDE_CODE_ESSENTIAL_TRAFFIC_ONLY") in ["1", "true"]
  end
end
