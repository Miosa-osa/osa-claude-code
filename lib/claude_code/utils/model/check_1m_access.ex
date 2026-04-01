defmodule ClaudeCode.Utils.Model.Check1mAccess do
  @moduledoc """
  1M-context access checks for Opus and Sonnet.

  Ported from: src/utils/model/check1mAccess.ts

  Determines whether the current user can access the 1M-context variants of
  Opus and Sonnet.

  ## Rules

  - If 1M context is globally disabled (`CLAUDE_CODE_DISABLE_1M_CONTEXT`),
    returns `false` for both.
  - For Claude.ai subscribers, access is granted only when "extra usage" is
    enabled for their account (i.e., the cached disabled reason from the API
    allows it).
  - For non-subscribers (API / PAYG users), access is always granted.

  In this Elixir port, the `cachedExtraUsageDisabledReason` is read from
  `Application.get_env(:claude_code, :cached_extra_usage_disabled_reason)`.
  Populate this key from the Claude.ai limits API response.
  """

  # Disabled reasons that still mean "provisioned" (credits depleted but account
  # is enrolled in extra-usage billing).
  @provisioned_disabled_reasons [:out_of_credits]

  @not_provisioned_disabled_reasons [
    :overage_not_provisioned,
    :org_level_disabled,
    :org_level_disabled_until,
    :seat_tier_level_disabled,
    :member_level_disabled,
    :seat_tier_zero_credit_limit,
    :group_zero_credit_limit,
    :member_zero_credit_limit,
    :org_service_level_disabled,
    :org_service_zero_credit_limit,
    :no_limits_configured,
    :unknown
  ]

  # ── Public API ─────────────────────────────────────────────────────────

  @doc "Return true if the current session may use the Opus 1M context variant."
  @spec check_opus_1m_access?() :: boolean()
  def check_opus_1m_access? do
    if is_1m_context_disabled?() do
      false
    else
      if is_claude_ai_subscriber?() do
        is_extra_usage_enabled?()
      else
        # Non-subscribers (API / PAYG) have access
        true
      end
    end
  end

  @doc "Return true if the current session may use the Sonnet 1M context variant."
  @spec check_sonnet_1m_access?() :: boolean()
  def check_sonnet_1m_access? do
    if is_1m_context_disabled?() do
      false
    else
      if is_claude_ai_subscriber?() do
        is_extra_usage_enabled?()
      else
        true
      end
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  # Returns true when extra-usage credits are available for the subscriber.
  defp is_extra_usage_enabled? do
    reason = Application.get_env(:claude_code, :cached_extra_usage_disabled_reason, :undefined)

    cond do
      reason == :undefined ->
        # No cache yet — fail conservatively
        false

      is_nil(reason) ->
        # null → no disabled reason from API → extra usage is enabled
        true

      reason in @provisioned_disabled_reasons ->
        true

      reason in @not_provisioned_disabled_reasons ->
        false

      true ->
        false
    end
  end

  defp is_claude_ai_subscriber? do
    sub = Application.get_env(:claude_code, :subscription_type)
    sub != nil && sub != :payg
  end

  defp is_1m_context_disabled? do
    System.get_env("CLAUDE_CODE_DISABLE_1M_CONTEXT") in ["1", "true", "TRUE"]
  end
end
