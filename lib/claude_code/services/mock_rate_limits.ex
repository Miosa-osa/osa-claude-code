defmodule ClaudeCode.Services.MockRateLimits do
  @moduledoc """
  Mock rate-limit headers for internal testing (Ant-only).

  Allows Anthropic employees to simulate various rate-limiting scenarios
  without hitting real subscription limits. Controlled via the `/mock-limits`
  slash command.

  ## Warning

  This is for internal testing and demo purposes only. The mock headers may
  not exactly match the API specification or real-world behaviour. Always
  validate against actual API responses before relying on this for production
  features.

  ## Usage

      # Enable a canned scenario
      MockRateLimits.set_scenario(:session_limit_reached)

      # Toggle individual headers
      MockRateLimits.set_header("status", "rejected")
      MockRateLimits.set_header("reset", "5")    # 5 hours from now

      # Inspect current state
      MockRateLimits.get_status()

      # Clear everything
      MockRateLimits.clear_headers()

  Ported from: src/services/mockRateLimits.ts
  """

  require Logger

  # ── Types ─────────────────────────────────────────────────────────────────

  @type scenario ::
          :normal
          | :session_limit_reached
          | :approaching_weekly_limit
          | :weekly_limit_reached
          | :overage_active
          | :overage_warning
          | :overage_exhausted
          | :out_of_credits
          | :org_zero_credit_limit
          | :org_spend_cap_hit
          | :member_zero_credit_limit
          | :seat_tier_zero_credit_limit
          | :opus_limit
          | :opus_warning
          | :sonnet_limit
          | :sonnet_warning
          | :fast_mode_limit
          | :fast_mode_short_limit
          | :extra_usage_required
          | :clear

  @type exceeded_limit :: %{
          type: :five_hour | :seven_day | :seven_day_opus | :seven_day_sonnet,
          resets_at: integer()
        }

  # ── ETS state ─────────────────────────────────────────────────────────────

  @ets_table :mock_rate_limits_state

  @default_mock_subscription "max"

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :public, :set])
      put_state(initial_state())
    end

    :ok
  end

  defp initial_state do
    %{
      headers: %{},
      enabled: false,
      headerless_429_message: nil,
      subscription_type: nil,
      fast_mode_duration_ms: nil,
      fast_mode_expires_at: nil,
      exceeded_limits: []
    }
  end

  defp get_state do
    ensure_table()

    case :ets.lookup(@ets_table, :state) do
      [{:state, s}] -> s
      [] -> initial_state()
    end
  end

  defp put_state(state) do
    ensure_table()
    :ets.insert(@ets_table, {:state, state})
    state
  end

  defp update_state(fun) do
    put_state(fun.(get_state()))
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Toggle an individual mock header by its short key.

  `value` can be `nil` or `"clear"` to remove the header. For `reset` and
  `overage-reset` keys a numeric string is treated as hours from now and
  converted to an absolute Unix timestamp.

  No-op when `USER_TYPE` is not `"ant"`.
  """
  @spec set_header(key :: String.t(), value :: String.t() | nil) :: :ok
  def set_header(key, value) do
    unless ant?(), do: :ok

    update_state(fn state ->
      state = %{state | enabled: true}

      full_key =
        if key == "retry-after",
          do: "retry-after",
          else: "anthropic-ratelimit-unified-#{key}"

      if is_nil(value) or value == "clear" do
        state = %{state | headers: Map.delete(state.headers, full_key)}

        state =
          if key == "claim" do
            %{state | exceeded_limits: []}
          else
            state
          end

        state =
          if key in ["status", "overage-status"] do
            update_retry_after(state)
          else
            state
          end

        maybe_disable(state)
      else
        value = maybe_convert_reset(key, value)

        state =
          if key == "claim" do
            handle_claim(state, value)
          else
            %{state | headers: Map.put(state.headers, full_key, value)}
          end

        state =
          if key in ["status", "overage-status"] do
            update_retry_after(state)
          else
            state
          end

        state
      end
    end)

    :ok
  end

  @doc """
  Set a canned mock scenario. Pass `:clear` to reset everything.

  No-op when `USER_TYPE` is not `"ant"`.
  """
  @spec set_scenario(scenario :: scenario()) :: :ok
  def set_scenario(:clear) do
    unless ant?(), do: :ok
    clear_headers()
  end

  def set_scenario(scenario) do
    unless ant?(), do: :ok

    update_state(fn state ->
      state = %{initial_state() | enabled: true, exceeded_limits: state.exceeded_limits}
      apply_scenario(scenario, state)
    end)

    :ok
  end

  @doc """
  Add an exceeded limit with a custom reset time (`hours_from_now`).

  No-op when `USER_TYPE` is not `"ant"`.
  """
  @spec add_exceeded_limit(
          type :: :five_hour | :seven_day | :seven_day_opus | :seven_day_sonnet,
          hours_from_now :: number()
        ) :: :ok
  def add_exceeded_limit(type, hours_from_now) do
    unless ant?(), do: :ok

    update_state(fn state ->
      resets_at = now_seconds() + round(hours_from_now * 3600)
      exceeded = Enum.reject(state.exceeded_limits, &(&1.type == type))
      exceeded = [%{type: type, resets_at: resets_at} | exceeded]
      state = %{state | enabled: true, exceeded_limits: exceeded}

      headers =
        if exceeded != [] do
          Map.put(state.headers, "anthropic-ratelimit-unified-status", "rejected")
        else
          state.headers
        end

      state = %{state | headers: headers}
      update_representative_claim(state)
    end)

    :ok
  end

  @doc """
  Set mock early-warning utilization headers for the given claim abbreviation.

  No-op when `USER_TYPE` is not `"ant"`.
  """
  @spec set_mock_early_warning(
          claim_abbrev :: String.t(),
          utilization :: float(),
          hours_from_now :: number() | nil
        ) :: :ok
  def set_mock_early_warning(claim_abbrev, utilization, hours_from_now \\ nil) do
    unless ant?(), do: :ok

    update_state(fn state ->
      state = %{state | enabled: true}
      state = clear_early_warning_headers(state)

      default_hours = if claim_abbrev == "5h", do: 4, else: 5 * 24
      hours = hours_from_now || default_hours
      resets_at = now_seconds() + round(hours * 3600)

      headers =
        state.headers
        |> Map.put(
          "anthropic-ratelimit-unified-#{claim_abbrev}-utilization",
          to_string(utilization)
        )
        |> Map.put("anthropic-ratelimit-unified-#{claim_abbrev}-reset", to_string(resets_at))
        |> Map.put(
          "anthropic-ratelimit-unified-#{claim_abbrev}-surpassed-threshold",
          to_string(utilization)
        )
        |> then(fn h ->
          if not Map.has_key?(h, "anthropic-ratelimit-unified-status") do
            Map.put(h, "anthropic-ratelimit-unified-status", "allowed")
          else
            h
          end
        end)

      %{state | headers: headers}
    end)

    :ok
  end

  @doc """
  Return all current mock headers, or `nil` when mocking is inactive.
  """
  @spec get_mock_headers() :: map() | nil
  def get_mock_headers do
    unless ant?(), do: nil

    state = get_state()

    if state.enabled and map_size(state.headers) > 0 do
      state.headers
    else
      nil
    end
  end

  @doc """
  Return the headerless-429 message for testing the entitlement-rejection path.
  """
  @spec get_mock_headerless_429_message() :: String.t() | nil
  def get_mock_headerless_429_message do
    unless ant?(), do: nil

    env_val = System.get_env("CLAUDE_MOCK_HEADERLESS_429")
    if env_val, do: env_val, else: get_state().headerless_429_message
  end

  @doc """
  Return the mock subscription type (or the default `"max"`) when active.
  """
  @spec get_mock_subscription_type() :: String.t() | nil
  def get_mock_subscription_type do
    unless ant?(), do: nil

    state = get_state()
    if state.enabled, do: state.subscription_type || @default_mock_subscription, else: nil
  end

  @doc """
  Return `true` if mock limits should be processed (replaces subscriber check).
  """
  @spec should_process_mock_limits?() :: boolean()
  def should_process_mock_limits? do
    if not ant?() do
      false
    else
      state = get_state()
      state.enabled or not is_nil(System.get_env("CLAUDE_MOCK_HEADERLESS_429"))
    end
  end

  @doc """
  Return `true` when mock rate limits are active.
  """
  @spec should_use_mock_subscription?() :: boolean()
  def should_use_mock_subscription? do
    ant?() and get_state().enabled and not is_nil(get_state().subscription_type)
  end

  @doc """
  Apply the current mock headers on top of real headers.

  Returns `headers` unchanged when mocking is not active.
  """
  @spec apply_mock_headers(headers :: map()) :: map()
  def apply_mock_headers(headers) when is_map(headers) do
    case get_mock_headers() do
      nil -> headers
      mock -> Map.merge(headers, mock)
    end
  end

  @doc """
  Return `true` if the fast-mode mock rate-limit scenario is active.
  """
  @spec mock_fast_mode_rate_limit_scenario?() :: boolean()
  def mock_fast_mode_rate_limit_scenario? do
    not is_nil(get_state().fast_mode_duration_ms)
  end

  @doc """
  Check whether a mock 429 should be thrown for fast-mode.

  Returns headers to inject into the error, or `nil` if no mock should fire.
  """
  @spec check_mock_fast_mode_rate_limit(is_fast_mode_active :: boolean()) :: map() | nil
  def check_mock_fast_mode_rate_limit(is_fast_mode_active \\ false) do
    state = get_state()
    if is_nil(state.fast_mode_duration_ms), do: nil

    unless is_fast_mode_active, do: nil

    expires_at = state.fast_mode_expires_at

    if not is_nil(expires_at) and System.os_time(:millisecond) >= expires_at do
      clear_headers()
      nil
    else
      actual_expires_at =
        if is_nil(expires_at) do
          new_exp = System.os_time(:millisecond) + state.fast_mode_duration_ms
          update_state(fn s -> %{s | fast_mode_expires_at: new_exp} end)
          new_exp
        else
          expires_at
        end

      remaining_ms = actual_expires_at - System.os_time(:millisecond)
      retry_after = max(1, ceil(remaining_ms / 1000))

      Map.put(state.headers, "retry-after", to_string(retry_after))
    end
  end

  @doc """
  Set the mock subscription type.

  No-op when `USER_TYPE` is not `"ant"`.
  """
  @spec set_mock_subscription_type(String.t() | nil) :: :ok
  def set_mock_subscription_type(subscription_type) do
    unless ant?(), do: :ok

    update_state(fn s ->
      %{s | enabled: true, subscription_type: subscription_type}
    end)

    :ok
  end

  @doc """
  Return a human-readable summary of the currently active mock state.
  """
  @spec get_status() :: String.t()
  def get_status do
    state = get_state()

    if not state.enabled and map_size(state.headers) == 0 and is_nil(state.subscription_type) do
      "No mock headers active (using real limits)"
    else
      effective = state.subscription_type || @default_mock_subscription
      sub_note = if state.subscription_type, do: " (explicitly set)", else: " (default)"

      header_lines =
        Enum.map(state.headers, fn {key, value} ->
          formatted =
            key
            |> String.replace("anthropic-ratelimit-unified-", "")
            |> String.replace("-", " ")
            |> String.split(" ")
            |> Enum.map(&String.capitalize/1)
            |> Enum.join(" ")

          if String.contains?(key, "reset") and value do
            ts = String.to_integer(value)
            dt = DateTime.from_unix!(ts) |> to_string()
            "  #{formatted}: #{value} (#{dt})"
          else
            "  #{formatted}: #{value}"
          end
        end)

      exceeded_lines =
        if state.exceeded_limits != [] do
          ["\nExceeded limits (contributing to representative claim):"] ++
            Enum.map(state.exceeded_limits, fn l ->
              dt = DateTime.from_unix!(l.resets_at) |> to_string()
              "  #{l.type}: resets at #{dt}"
            end)
        else
          []
        end

      (["Active mock headers:", "  Subscription Type: #{effective}#{sub_note}"] ++
         header_lines ++ exceeded_lines)
      |> Enum.join("\n")
    end
  end

  @doc """
  Clear all mock state.
  """
  @spec clear_headers() :: :ok
  def clear_headers do
    put_state(initial_state())
    :ok
  end

  @doc """
  Return the description for a canned scenario.
  """
  @spec scenario_description(scenario :: scenario()) :: String.t()
  def scenario_description(scenario) do
    case scenario do
      :normal -> "Normal usage, no limits"
      :session_limit_reached -> "Session rate limit exceeded"
      :approaching_weekly_limit -> "Approaching weekly aggregate limit"
      :weekly_limit_reached -> "Weekly aggregate limit exceeded"
      :overage_active -> "Using extra usage (overage active)"
      :overage_warning -> "Approaching extra usage limit"
      :overage_exhausted -> "Both subscription and extra usage limits exhausted"
      :out_of_credits -> "Out of extra usage credits (wallet empty)"
      :org_zero_credit_limit -> "Org spend cap is zero (no extra usage budget)"
      :org_spend_cap_hit -> "Org spend cap hit for the month"
      :member_zero_credit_limit -> "Member limit is zero (admin can allocate more)"
      :seat_tier_zero_credit_limit -> "Seat tier limit is zero (admin can allocate more)"
      :opus_limit -> "Opus limit reached"
      :opus_warning -> "Approaching Opus limit"
      :sonnet_limit -> "Sonnet limit reached"
      :sonnet_warning -> "Approaching Sonnet limit"
      :fast_mode_limit -> "Fast mode rate limit"
      :fast_mode_short_limit -> "Fast mode rate limit (short)"
      :extra_usage_required -> "Headerless 429: Extra usage required for 1M context"
      :clear -> "Clear mock headers (use real limits)"
      _ -> "Unknown scenario"
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp ant?, do: System.get_env("USER_TYPE") == "ant"

  defp now_seconds, do: System.os_time(:second)

  defp maybe_convert_reset(key, value) when key in ["reset", "overage-reset"] do
    case Integer.parse(value) do
      {hours, ""} -> to_string(now_seconds() + hours * 3600)
      _ -> value
    end
  end

  defp maybe_convert_reset(_key, value), do: value

  defp handle_claim(state, value) do
    valid = ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"]

    if value in valid do
      resets_at =
        cond do
          value == "five_hour" -> now_seconds() + 5 * 3600
          String.starts_with?(value, "seven_day") -> now_seconds() + 7 * 24 * 3600
          true -> now_seconds() + 3600
        end

      exceeded =
        [%{type: String.to_atom(value), resets_at: resets_at} | Enum.reject(state.exceeded_limits, &(to_string(&1.type) == value))]

      state = %{state | exceeded_limits: exceeded}
      update_representative_claim(state)
    else
      state
    end
  end

  defp update_representative_claim(%{exceeded_limits: []} = state) do
    headers =
      state.headers
      |> Map.delete("anthropic-ratelimit-unified-representative-claim")
      |> Map.delete("anthropic-ratelimit-unified-reset")
      |> Map.delete("retry-after")

    %{state | headers: headers}
  end

  defp update_representative_claim(state) do
    furthest = Enum.max_by(state.exceeded_limits, & &1.resets_at)

    headers =
      state.headers
      |> Map.put("anthropic-ratelimit-unified-representative-claim", to_string(furthest.type))
      |> Map.put("anthropic-ratelimit-unified-reset", to_string(furthest.resets_at))

    headers =
      if state.headers["anthropic-ratelimit-unified-status"] == "rejected" do
        overage = state.headers["anthropic-ratelimit-unified-overage-status"]

        if is_nil(overage) or overage == "rejected" do
          remaining = max(0, furthest.resets_at - now_seconds())
          Map.put(headers, "retry-after", to_string(remaining))
        else
          Map.delete(headers, "retry-after")
        end
      else
        Map.delete(headers, "retry-after")
      end

    %{state | headers: headers}
  end

  defp update_retry_after(state) do
    status = state.headers["anthropic-ratelimit-unified-status"]
    overage = state.headers["anthropic-ratelimit-unified-overage-status"]
    reset = state.headers["anthropic-ratelimit-unified-reset"]

    headers =
      if status == "rejected" and (is_nil(overage) or overage == "rejected") and reset do
        remaining = max(0, String.to_integer(reset) - now_seconds())
        Map.put(state.headers, "retry-after", to_string(remaining))
      else
        Map.delete(state.headers, "retry-after")
      end

    %{state | headers: headers}
  end

  defp clear_early_warning_headers(state) do
    to_delete = [
      "anthropic-ratelimit-unified-5h-utilization",
      "anthropic-ratelimit-unified-5h-reset",
      "anthropic-ratelimit-unified-5h-surpassed-threshold",
      "anthropic-ratelimit-unified-7d-utilization",
      "anthropic-ratelimit-unified-7d-reset",
      "anthropic-ratelimit-unified-7d-surpassed-threshold"
    ]

    %{state | headers: Map.drop(state.headers, to_delete)}
  end

  defp maybe_disable(state) do
    if map_size(state.headers) == 0, do: %{state | enabled: false}, else: state
  end

  # Applies scenario headers to a freshly-reset state
  defp apply_scenario(scenario, state) do
    five_h = now_seconds() + 5 * 3600
    seven_d = now_seconds() + 7 * 24 * 3600

    end_of_month =
      Date.utc_today()
      |> Date.beginning_of_month()
      |> Date.add(32)
      |> Date.beginning_of_month()
      |> Date.to_erl()
      |> then(fn {y, m, d} -> :calendar.datetime_to_gregorian_seconds({{y, m, d}, {0, 0, 0}}) - 62_167_219_200 end)

    case scenario do
      :normal ->
        headers = %{
          "anthropic-ratelimit-unified-status" => "allowed",
          "anthropic-ratelimit-unified-reset" => to_string(five_h)
        }
        %{state | headers: headers}

      :session_limit_reached ->
        exceeded = [%{type: :five_hour, resets_at: five_h}]
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        %{state | headers: Map.put(state.headers, "anthropic-ratelimit-unified-status", "rejected")}

      :approaching_weekly_limit ->
        headers = %{
          "anthropic-ratelimit-unified-status" => "allowed_warning",
          "anthropic-ratelimit-unified-reset" => to_string(seven_d),
          "anthropic-ratelimit-unified-representative-claim" => "seven_day"
        }
        %{state | headers: headers}

      :weekly_limit_reached ->
        exceeded = [%{type: :seven_day, resets_at: seven_d}]
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        %{state | headers: Map.put(state.headers, "anthropic-ratelimit-unified-status", "rejected")}

      :overage_active ->
        exceeded = if state.exceeded_limits == [], do: [%{type: :five_hour, resets_at: five_h}], else: state.exceeded_limits
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        headers = state.headers
          |> Map.put("anthropic-ratelimit-unified-status", "rejected")
          |> Map.put("anthropic-ratelimit-unified-overage-status", "allowed")
          |> Map.put("anthropic-ratelimit-unified-overage-reset", to_string(end_of_month))
        %{state | headers: headers}

      :overage_warning ->
        exceeded = if state.exceeded_limits == [], do: [%{type: :five_hour, resets_at: five_h}], else: state.exceeded_limits
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        headers = state.headers
          |> Map.put("anthropic-ratelimit-unified-status", "rejected")
          |> Map.put("anthropic-ratelimit-unified-overage-status", "allowed_warning")
          |> Map.put("anthropic-ratelimit-unified-overage-reset", to_string(end_of_month))
        %{state | headers: headers}

      :overage_exhausted ->
        exceeded = if state.exceeded_limits == [], do: [%{type: :five_hour, resets_at: five_h}], else: state.exceeded_limits
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        headers = state.headers
          |> Map.put("anthropic-ratelimit-unified-status", "rejected")
          |> Map.put("anthropic-ratelimit-unified-overage-status", "rejected")
          |> Map.put("anthropic-ratelimit-unified-overage-reset", to_string(end_of_month))
        %{state | headers: headers}

      s when s in [:out_of_credits, :org_zero_credit_limit, :org_spend_cap_hit,
                   :member_zero_credit_limit, :seat_tier_zero_credit_limit] ->
        reason = case s do
          :out_of_credits -> "out_of_credits"
          :org_zero_credit_limit -> "org_service_zero_credit_limit"
          :org_spend_cap_hit -> "org_level_disabled_until"
          :member_zero_credit_limit -> "member_zero_credit_limit"
          :seat_tier_zero_credit_limit -> "seat_tier_zero_credit_limit"
        end
        exceeded = if state.exceeded_limits == [], do: [%{type: :five_hour, resets_at: five_h}], else: state.exceeded_limits
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        headers = state.headers
          |> Map.put("anthropic-ratelimit-unified-status", "rejected")
          |> Map.put("anthropic-ratelimit-unified-overage-status", "rejected")
          |> Map.put("anthropic-ratelimit-unified-overage-disabled-reason", reason)
          |> Map.put("anthropic-ratelimit-unified-overage-reset", to_string(end_of_month))
        %{state | headers: headers}

      :opus_limit ->
        exceeded = [%{type: :seven_day_opus, resets_at: seven_d}]
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        %{state | headers: Map.put(state.headers, "anthropic-ratelimit-unified-status", "rejected")}

      :opus_warning ->
        headers = %{
          "anthropic-ratelimit-unified-status" => "allowed_warning",
          "anthropic-ratelimit-unified-reset" => to_string(seven_d),
          "anthropic-ratelimit-unified-representative-claim" => "seven_day_opus"
        }
        %{state | headers: headers}

      :sonnet_limit ->
        exceeded = [%{type: :seven_day_sonnet, resets_at: seven_d}]
        state = %{state | exceeded_limits: exceeded}
        state = update_representative_claim(state)
        %{state | headers: Map.put(state.headers, "anthropic-ratelimit-unified-status", "rejected")}

      :sonnet_warning ->
        headers = %{
          "anthropic-ratelimit-unified-status" => "allowed_warning",
          "anthropic-ratelimit-unified-reset" => to_string(seven_d),
          "anthropic-ratelimit-unified-representative-claim" => "seven_day_sonnet"
        }
        %{state | headers: headers}

      :fast_mode_limit ->
        state = update_representative_claim(state)
        headers = Map.put(state.headers, "anthropic-ratelimit-unified-status", "rejected")
        %{state | headers: headers, fast_mode_duration_ms: 10 * 60 * 1000}

      :fast_mode_short_limit ->
        state = update_representative_claim(state)
        headers = Map.put(state.headers, "anthropic-ratelimit-unified-status", "rejected")
        %{state | headers: headers, fast_mode_duration_ms: 10 * 1000}

      :extra_usage_required ->
        %{state | headerless_429_message: "Extra usage is required for long context requests."}

      _ ->
        state
    end
  end
end
