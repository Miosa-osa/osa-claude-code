defmodule ClaudeCode.Services.RateLimitMessages do
  @moduledoc """
  Centralized rate-limit message generation.

  Single source of truth for all rate-limit-related user-facing messages.
  Covers both hard error states (quota exceeded) and soft warning states
  (approaching a limit) for Claude.ai subscribers.

  ## Message types

  - **Error messages** (`get_rate_limit_error_message/2`) — returned when
    `status: :rejected`. Displayed inline in the conversation.
  - **Warning messages** (`get_rate_limit_warning/2`) — returned when
    `status: :allowed_warning` and utilization exceeds the threshold.
    Displayed in the footer.
  - **Overage transition** (`get_using_overage_text/1`) — transient
    notification shown once when the subscriber rolls over into extra usage.

  ## Prefix list

  `rate_limit_error_prefixes/0` exports the known message prefixes so UI
  components can detect rate-limit messages without fragile string matching.

  Ported from: src/services/rateLimitMessages.ts
  """

  alias ClaudeCode.Services.ClaudeAiLimits

  @feedback_channel_ant "#briarpatch-cc"
  @warning_utilization_threshold 0.7

  # ── Types ─────────────────────────────────────────────────────────────────

  @type rate_limit_message :: %{
          required(:message) => String.t(),
          required(:severity) => :error | :warning
        }

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  All known rate-limit error message prefixes.

  Use this list to detect rate-limit messages without fragile `String.starts_with?` calls.
  """
  @spec rate_limit_error_prefixes() :: [String.t()]
  def rate_limit_error_prefixes do
    [
      "You've hit your",
      "You've used",
      "You're now using extra usage",
      "You're close to",
      "You're out of extra usage"
    ]
  end

  @doc """
  Return `true` when `text` starts with a known rate-limit error prefix.
  """
  @spec rate_limit_error_message?(text :: String.t()) :: boolean()
  def rate_limit_error_message?(text) when is_binary(text) do
    Enum.any?(rate_limit_error_prefixes(), &String.starts_with?(text, &1))
  end

  @doc """
  Return the appropriate rate-limit message for the given limit state, or `nil`.

  The returned map has `:message` (string) and `:severity` (`:error` | `:warning`).
  """
  @spec get_rate_limit_message(limits :: ClaudeAiLimits.limits(), model :: String.t()) ::
          rate_limit_message() | nil
  def get_rate_limit_message(limits, model) do
    cond do
      limits[:is_using_overage] ->
        # Check for approaching-overage warning
        if limits[:overage_status] == :allowed_warning do
          %{message: "You're close to your extra usage spending limit", severity: :warning}
        else
          nil
        end

      limits.status == :rejected ->
        %{message: get_limit_reached_text(limits, model), severity: :error}

      limits.status == :allowed_warning ->
        # Suppress warnings when utilization is below threshold
        if limits[:utilization] != nil and limits[:utilization] < @warning_utilization_threshold do
          nil
        else
          # Suppress warning for Team/Enterprise users with extra usage enabled
          # (they will roll over seamlessly)
          if team_or_enterprise_with_extra_usage_non_billing?() do
            nil
          else
            case get_early_warning_text(limits) do
              nil -> nil
              text -> %{message: text, severity: :warning}
            end
          end
        end

      true ->
        nil
    end
  end

  @doc """
  Return only the error message from `get_rate_limit_message/2`, or `nil`.

  Used in API error handling (`errors.ts` equivalent).
  """
  @spec get_rate_limit_error_message(limits :: ClaudeAiLimits.limits(), model :: String.t()) ::
          String.t() | nil
  def get_rate_limit_error_message(limits, model) do
    case get_rate_limit_message(limits, model) do
      %{severity: :error, message: msg} -> msg
      _ -> nil
    end
  end

  @doc """
  Return only the warning message from `get_rate_limit_message/2`, or `nil`.

  Used for the UI footer (errors are shown inline, not in the footer).
  """
  @spec get_rate_limit_warning(limits :: ClaudeAiLimits.limits(), model :: String.t()) ::
          String.t() | nil
  def get_rate_limit_warning(limits, model) do
    case get_rate_limit_message(limits, model) do
      %{severity: :warning, message: msg} -> msg
      _ -> nil
    end
  end

  @doc """
  Return the notification text for the overage-mode transition.

  Shown once when the subscriber's standard limit is exhausted and they
  roll over into extra usage credits.
  """
  @spec get_using_overage_text(limits :: ClaudeAiLimits.limits()) :: String.t()
  def get_using_overage_text(limits) do
    reset_time =
      if limits[:resets_at] do
        format_reset_time(limits.resets_at, true)
      else
        ""
      end

    limit_name =
      case limits[:rate_limit_type] do
        :five_hour -> "session limit"
        :seven_day -> "weekly limit"
        :seven_day_opus -> "Opus limit"
        :seven_day_sonnet ->
          subscription_type = get_subscription_type()
          if subscription_type in ["pro", "enterprise"], do: "weekly limit", else: "Sonnet limit"
        _ -> nil
      end

    if is_nil(limit_name) do
      "Now using extra usage"
    else
      reset_msg = if reset_time != "", do: " · Your #{limit_name} resets #{reset_time}", else: ""
      "You're now using extra usage#{reset_msg}"
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp get_limit_reached_text(limits, model) do
    resets_at = limits[:resets_at]
    reset_time = if resets_at, do: format_reset_time(resets_at, true)
    overage_resets_at = limits[:overage_resets_at]
    overage_reset_time = if overage_resets_at, do: format_reset_time(overage_resets_at, true)
    reset_msg = if reset_time, do: " · resets #{reset_time}", else: ""

    cond do
      limits[:overage_status] == :rejected ->
        # Both subscription and overage exhausted
        overage_reset_msg =
          cond do
            resets_at && overage_resets_at ->
              if resets_at < overage_resets_at,
                do: " · resets #{reset_time}",
                else: " · resets #{overage_reset_time}"

            reset_time -> " · resets #{reset_time}"
            overage_reset_time -> " · resets #{overage_reset_time}"
            true -> ""
          end

        if limits[:overage_disabled_reason] == :out_of_credits do
          "You're out of extra usage#{overage_reset_msg}"
        else
          format_limit_reached_text("limit", overage_reset_msg, model)
        end

      limits[:rate_limit_type] == :seven_day_sonnet ->
        subscription_type = get_subscription_type()
        limit = if subscription_type in ["pro", "enterprise"], do: "weekly limit", else: "Sonnet limit"
        format_limit_reached_text(limit, reset_msg, model)

      limits[:rate_limit_type] == :seven_day_opus ->
        format_limit_reached_text("Opus limit", reset_msg, model)

      limits[:rate_limit_type] == :seven_day ->
        format_limit_reached_text("weekly limit", reset_msg, model)

      limits[:rate_limit_type] == :five_hour ->
        format_limit_reached_text("session limit", reset_msg, model)

      true ->
        format_limit_reached_text("usage limit", reset_msg, model)
    end
  end

  defp get_early_warning_text(limits) do
    limit_name =
      case limits[:rate_limit_type] do
        :seven_day -> "weekly limit"
        :five_hour -> "session limit"
        :seven_day_opus -> "Opus limit"
        :seven_day_sonnet -> "Sonnet limit"
        :overage -> "extra usage"
        _ -> nil
      end

    if is_nil(limit_name) do
      nil
    else
      used = if limits[:utilization], do: floor(limits[:utilization] * 100)
      reset_time = if limits[:resets_at], do: format_reset_time(limits.resets_at, true)
      upsell = get_warning_upsell_text(limits[:rate_limit_type])

      # For overage, adjust display name
      display_name =
        if limits[:rate_limit_type] == :overage, do: "#{limit_name} limit", else: limit_name

      base =
        cond do
          used && reset_time -> "You've used #{used}% of your #{limit_name} · resets #{reset_time}"
          used -> "You've used #{used}% of your #{limit_name}"
          reset_time -> "Approaching #{display_name} · resets #{reset_time}"
          true -> "Approaching #{display_name}"
        end

      if upsell, do: "#{base} · #{upsell}", else: base
    end
  end

  defp get_warning_upsell_text(rate_limit_type) do
    subscription_type = get_subscription_type()
    has_extra_usage = has_extra_usage_enabled?()
    overage_provisioning_allowed = overage_provisioning_allowed?()

    cond do
      rate_limit_type == :five_hour ->
        cond do
          subscription_type in ["team", "enterprise"] ->
            if not has_extra_usage and overage_provisioning_allowed,
              do: "/extra-usage to request more",
              else: nil

          subscription_type in ["pro", "max"] ->
            "/upgrade to keep using Claude Code"

          true ->
            nil
        end

      rate_limit_type == :overage ->
        if subscription_type in ["team", "enterprise"] and not has_extra_usage and
             overage_provisioning_allowed do
          "/extra-usage to request more"
        else
          nil
        end

      true ->
        # Weekly limit warnings don't show upsell
        nil
    end
  end

  defp format_limit_reached_text(limit, reset_message, _model) do
    if System.get_env("USER_TYPE") == "ant" do
      "You've hit your #{limit}#{reset_message}. If you have feedback about this limit, post in #{@feedback_channel_ant}. You can reset your limits with /reset-limits"
    else
      "You've hit your #{limit}#{reset_message}"
    end
  end

  defp format_reset_time(resets_at_seconds, relative) do
    case Application.get_env(:claude_code, :format_reset_time_fn) do
      f when is_function(f, 2) ->
        f.(resets_at_seconds, relative)

      _ ->
        # Default: ISO datetime
        case DateTime.from_unix(round(resets_at_seconds)) do
          {:ok, dt} ->
            if relative do
              now = DateTime.utc_now() |> DateTime.to_unix()
              diff = round(resets_at_seconds) - now

              cond do
                diff < 60 -> "in #{diff}s"
                diff < 3600 -> "in #{div(diff, 60)}m"
                diff < 86400 -> "in #{div(diff, 3600)}h"
                true -> "in #{div(diff, 86400)}d"
              end
            else
              Calendar.strftime(dt, "%b %-d at %-I:%M %p")
            end

          _ ->
            ""
        end
    end
  end

  defp get_subscription_type do
    Application.get_env(:claude_code, :subscription_type, nil)
  end

  defp has_extra_usage_enabled? do
    Application.get_env(:claude_code, :has_extra_usage_enabled, false)
  end

  defp overage_provisioning_allowed? do
    Application.get_env(:claude_code, :overage_provisioning_allowed, false)
  end

  defp team_or_enterprise_with_extra_usage_non_billing? do
    subscription_type = get_subscription_type()

    subscription_type in ["team", "enterprise"] and
      has_extra_usage_enabled?() and
      not Application.get_env(:claude_code, :has_billing_access, false)
  end
end
