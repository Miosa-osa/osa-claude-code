defmodule ClaudeCode.Commands.Usage do
  @moduledoc """
  `/usage` — show plan usage limits.

  Ported from:
    src/commands/usage/index.ts
    src/commands/usage/usage.tsx

  ## Behaviour

  The TS source renders a `<Settings>` component pre-opened on the "Usage"
  tab, which displays the current claude.ai subscription limits (messages
  used vs total, reset time, etc.).

  In this Elixir port `call/1` returns a structured result containing the
  current usage data so the CLI layer can format and display it.

  ## Availability

  Available only on `claude-ai` (OAuth / claude.ai subscriber accounts).
  `is_enabled?/0` returns `false` for API-key-only users.

  ## Data source

  Delegates to `ClaudeCode.Services.PolicyLimits` and the claude.ai limits
  service for current counts.
  """

  alias ClaudeCode.Services.PolicyLimits
  alias ClaudeCode.Utils.Auth

  @name "usage"
  @description "Show plan usage limits"
  @type_tag :local_jsx
  @availability [:claude_ai]

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  @spec availability() :: [atom()]
  def availability, do: @availability

  @doc "Returns `true` only for claude.ai subscriber accounts."
  @spec is_enabled?() :: boolean()
  def is_enabled? do
    Auth.claude_ai_subscriber?()
  end

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the usage command.

  Returns `{:ok, usage_map}` where `usage_map` contains at minimum:
    * `:subscription_type` — e.g. `"max"`, `"pro"`, `"free"`
    * `:is_using_overage`  — boolean
    * `:limits`            — map with rate-limit fields (or `nil`)

  Returns `{:error, String.t()}` when usage data cannot be fetched.
  """
  @spec call(keyword()) :: {:ok, map()} | {:error, String.t()}
  def call(_opts \\ []) do
    subscription_type = Auth.get_subscription_type()
    limits = PolicyLimits.current_limits()

    {:ok,
     %{
       view: :usage,
       subscription_type: subscription_type,
       limits: limits,
       is_using_overage: limits[:is_using_overage] || false
     }}
  end
end
