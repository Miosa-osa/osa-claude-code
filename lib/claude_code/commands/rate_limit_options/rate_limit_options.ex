defmodule ClaudeCode.Commands.RateLimitOptions do
  @moduledoc """
  `/rate-limit-options` — show options when the rate limit is reached.

  Ported from:
    src/commands/rate-limit-options/index.ts
    src/commands/rate-limit-options/rate-limit-options.tsx

  ## Behaviour

  This command is displayed internally (not in `/help`) when the user hits a
  rate limit.  It presents a menu of actions:

  1. **Extra usage** — switch to overage billing or request more from admin
  2. **Upgrade plan** — upgrade to a higher tier (hidden for Max 20x and
     Team/Enterprise accounts)
  3. **Wait** — stop and wait for limits to reset

  ## Option visibility logic

  `build_options/1` replicates the `useMemo` logic from the TS component:

  * Extra-usage option:
    - Hidden entirely for non-admin Team/Enterprise when org spend cap is
      depleted (`out_of_credits`, `org_level_disabled_until`,
      `org_service_zero_credit_limit`).
    - Label varies: "Request more" for overage/warning states, otherwise
      "Switch to extra usage" / "Add funds".
  * Upgrade option:
    - Hidden for Max 20x subscribers.
    - Hidden for Team/Enterprise accounts.
    - Only shown when `upgrade.isEnabled()` — i.e. available on claude.ai.

  ## Feature flag

  The `tengu_jade_anvil_4` Growthbook flag controls whether action options
  are shown before or after the "Stop and wait" option (`buy_first`).

  ## Availability

  Enabled only for claude.ai subscribers (`is_enabled?/0`).
  Hidden from `/help` always (`is_visible?/0`).

  ## Related modules

  * `ClaudeCode.Services.PolicyLimits` — `current_limits/0` for overage status
  * `ClaudeCode.Utils.Auth` — subscription type, rate limit tier
  * `ClaudeCode.Services.Analytics` — feature flag lookup
  """

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Services.PolicyLimits
  alias ClaudeCode.Utils.Auth

  @name "rate-limit-options"
  @description "Show options when rate limit is reached"
  @type_tag :local_jsx

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  @doc "Returns `true` only for claude.ai subscribers."
  @spec is_enabled?() :: boolean()
  def is_enabled?, do: Auth.claude_ai_subscriber?()

  @doc "Always hidden from `/help` — only used internally."
  @spec is_visible?() :: boolean()
  def is_visible?, do: false

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the rate-limit-options command.

  Returns `{:ok, options}` where `options` is an ordered list of maps:

  ```
  [
    %{value: :extra_usage,  label: "Switch to extra usage"},
    %{value: :upgrade,      label: "Upgrade your plan"},
    %{value: :cancel,       label: "Stop and wait for limit to reset"}
  ]
  ```

  The order depends on the `tengu_jade_anvil_4` feature flag.
  """
  @spec call(keyword()) :: {:ok, [map()]} | {:error, String.t()}
  def call(_opts \\ []) do
    unless is_enabled?() do
      {:error, "This command is only available for claude.ai subscribers."}
    else
      options = build_options()
      {:ok, options}
    end
  end

  @doc """
  Build the ordered list of rate-limit options for the current account.

  Mirrors the `useMemo` callback in `RateLimitOptionsMenu`.
  """
  @spec build_options() :: [map()]
  def build_options do
    limits = PolicyLimits.current_limits()
    subscription_type = Auth.get_subscription_type()
    rate_limit_tier = Auth.get_rate_limit_tier()
    has_extra_usage_enabled = Auth.oauth_account_info()[:has_extra_usage_enabled] == true
    is_max = subscription_type == :max
    is_max_20x = is_max and rate_limit_tier == "default_claude_max_20x"
    is_team_or_enterprise = subscription_type in [:team, :enterprise]
    has_billing_access = Auth.has_claude_ai_billing_access?()

    # Feature flag: show buy/upgrade options first or last
    buy_first = Analytics.get_feature_flag("tengu_jade_anvil_4", false)

    action_options = build_action_options(limits, is_team_or_enterprise, is_max_20x,
                                         has_billing_access, has_extra_usage_enabled)

    cancel_option = %{
      value: :cancel,
      label: "Stop and wait for limit to reset"
    }

    if buy_first do
      action_options ++ [cancel_option]
    else
      [cancel_option | action_options]
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec build_action_options(map(), boolean(), boolean(), boolean(), boolean()) :: [map()]
  defp build_action_options(limits, is_team_or_enterprise, is_max_20x,
                            has_billing_access, has_extra_usage_enabled) do
    options = []

    # Extra-usage option
    options =
      if extra_usage_enabled?() do
        needs_admin = is_team_or_enterprise and not has_billing_access

        # Org spend cap depleted — non-admins can't request more
        org_cap_depleted =
          limits[:overage_disabled_reason] in [
            "out_of_credits",
            "org_level_disabled_until",
            "org_service_zero_credit_limit"
          ]

        if needs_admin and org_cap_depleted do
          # Don't add extra-usage option
          options
        else
          is_overage_state =
            limits[:overage_status] in ["rejected", "allowed_warning"]

          label =
            if needs_admin do
              if is_overage_state, do: "Request more", else: "Request extra usage"
            else
              if has_extra_usage_enabled do
                "Add funds to continue with extra usage"
              else
                "Switch to extra usage"
              end
            end

          options ++ [%{value: :extra_usage, label: label}]
        end
      else
        options
      end

    # Upgrade option
    if not is_max_20x and not is_team_or_enterprise and upgrade_enabled?() do
      options ++ [%{value: :upgrade, label: "Upgrade your plan"}]
    else
      options
    end
  end

  # Feature-flag driven — mirrors `extraUsage.isEnabled()` in TS
  @spec extra_usage_enabled?() :: boolean()
  defp extra_usage_enabled? do
    # Check via policy limits whether extra usage is available
    PolicyLimits.feature_allowed?("allow_extra_usage")
  end

  # Mirrors `upgrade.isEnabled()` — only on claude.ai
  @spec upgrade_enabled?() :: boolean()
  defp upgrade_enabled? do
    Auth.claude_ai_subscriber?() and Auth.get_subscription_type() not in [:enterprise, :team]
  end
end
