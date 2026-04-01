defmodule ClaudeCode.Commands.Cost do
  @moduledoc """
  `/cost` — show total cost and duration of the current session.

  Ported from:
    src/commands/cost/index.ts
    src/commands/cost/cost.ts

  ## Behaviour

  * For **claude.ai subscribers** — API usage is covered by the subscription.
    * If `is_using_overage` is `true`, show the overage message.
    * Otherwise show the subscription message.
    * If `USER_TYPE=ant` is set (Anthropic employee), append the actual cost
      figure even for subscribers.
  * For **API key users** — show the formatted total cost directly.

  ## Visibility

  Hidden for claude.ai subscribers unless `USER_TYPE=ant` is set.
  `is_visible?/0` mirrors the `isHidden` getter in the TS source.

  ## Related modules

  * `ClaudeCode.CostTracker` — accumulates token usage and computes cost
  * `ClaudeCode.Utils.Auth` — subscription type detection
  * `ClaudeCode.Services.PolicyLimits` — current overage status
  """

  alias ClaudeCode.CostTracker
  alias ClaudeCode.Services.PolicyLimits
  alias ClaudeCode.Utils.Auth

  @name "cost"
  @description "Show the total cost and duration of the current session"
  @type_tag :local
  @supports_non_interactive true

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  @spec supports_non_interactive?() :: boolean()
  def supports_non_interactive?, do: @supports_non_interactive

  @doc """
  Returns `false` for Anthropic employees (they always see cost).
  Returns `false` for non-subscribers (they pay per token).
  Returns `true` for claude.ai subscribers (cost is subscription-covered).
  """
  @spec is_visible?() :: boolean()
  def is_visible? do
    if System.get_env("USER_TYPE") == "ant" do
      # Ant employees see cost even when subscribed
      true
    else
      # Hidden for subscribers; visible for API-key users
      not Auth.claude_ai_subscriber?()
    end
  end

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the cost command.

  Returns `{:ok, String.t()}` with a human-readable cost/usage summary.
  """
  @spec call(keyword()) :: {:ok, String.t()}
  def call(_opts \\ []) do
    is_subscriber = Auth.claude_ai_subscriber?()
    is_ant = System.get_env("USER_TYPE") == "ant"

    if is_subscriber do
      limits = PolicyLimits.current_limits()
      is_overage = limits[:is_using_overage] || false

      base_message =
        if is_overage do
          "You are currently using your overages to power your Claude Code usage. " <>
            "We will automatically switch you back to your subscription rate limits when they reset"
        else
          "You are currently using your subscription to power your Claude Code usage"
        end

      message =
        if is_ant do
          cost_line = CostTracker.format_total_cost()
          base_message <> "\n\n[ANT-ONLY] Showing cost anyway:\n #{cost_line}"
        else
          base_message
        end

      {:ok, message}
    else
      {:ok, CostTracker.format_total_cost()}
    end
  end
end
