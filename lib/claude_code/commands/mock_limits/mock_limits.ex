defmodule ClaudeCode.Commands.MockLimits do
  @moduledoc """
  `/mock-limits` — mock rate limits for development and testing.

  Ported from: src/commands/mock-limits/index.js

  ## TypeScript Source

  The TypeScript source compiles to a disabled stub:

  ```js
  export default { isEnabled: () => false, isHidden: true, name: 'stub' };
  ```

  This command is an internal Anthropic development tool for simulating rate
  limit responses during local testing of the rate limit UX flow.

  ## Elixir Port

  The command is retained as a **disabled, hidden** command. It exposes a
  `simulate/1` helper for triggering mock rate limit states in test
  environments.

  ## Rate limit states

  The mock supports the same states that the real policy-limits endpoint can
  return:

  * `:primary_limit` — primary usage limit reached
  * `:overage_limit` — overage/extra-usage limit reached
  * `:org_limit` — organisation-level spend cap reached
  * `:no_limit` — no active limits (reset/clear)

  ## Usage (development only)

  ```elixir
  # In tests / IEx dev sessions:
  ClaudeCode.Commands.MockLimits.simulate(:primary_limit)
  ClaudeCode.Commands.MockLimits.simulate(:no_limit)
  ```
  """

  require Logger

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: "mock-limits"

  @spec description() :: String.t()
  def description, do: "Mock rate limits for development and testing"

  @doc "Always disabled — internal Anthropic tool."
  @spec enabled?() :: boolean()
  def enabled?, do: false

  @doc "Always hidden from /help."
  @spec hidden?() :: boolean()
  def hidden?, do: true

  # ── Mock State ─────────────────────────────────────────────────────────────

  @type limit_state ::
          :primary_limit
          | :overage_limit
          | :org_limit
          | :no_limit

  @doc """
  Simulate a rate-limit state.

  In development this can be used to exercise the rate-limit UX without
  actually hitting API limits. In production this is a no-op.

  Returns `{:ok, :simulated}` in development, `{:error, :disabled}` otherwise.
  """
  @spec simulate(limit_state()) :: {:ok, :simulated} | {:error, :disabled}
  def simulate(state) do
    if Mix.env() == :dev do
      Logger.info("[MockLimits] Simulating rate limit state: #{inspect(state)}")
      apply_mock_state(state)
      {:ok, :simulated}
    else
      {:error, :disabled}
    end
  rescue
    # Mix is not available in production releases
    _ -> {:error, :disabled}
  end

  @doc """
  Clear any active mock limit state.

  Equivalent to `simulate(:no_limit)`.
  """
  @spec clear() :: {:ok, :cleared} | {:error, :disabled}
  def clear do
    case simulate(:no_limit) do
      {:ok, :simulated} -> {:ok, :cleared}
      error -> error
    end
  end

  @doc """
  Return a human-readable description of each mock limit state.
  """
  @spec describe_state(limit_state()) :: String.t()
  def describe_state(:primary_limit),
    do: "Primary usage limit reached — user cannot send new messages"

  def describe_state(:overage_limit),
    do: "Extra-usage (overage) limit reached — user has run out of overage credits"

  def describe_state(:org_limit),
    do: "Organisation-level spend cap reached — entire org is blocked"

  def describe_state(:no_limit),
    do: "No active limits — all limits cleared (normal operation)"

  # ── Private ────────────────────────────────────────────────────────────────

  @spec apply_mock_state(limit_state()) :: :ok
  defp apply_mock_state(:primary_limit) do
    # Store mock state in process dictionary for dev tooling to read
    :persistent_term.put({__MODULE__, :mock_state}, :primary_limit)
    :ok
  end

  defp apply_mock_state(:overage_limit) do
    :persistent_term.put({__MODULE__, :mock_state}, :overage_limit)
    :ok
  end

  defp apply_mock_state(:org_limit) do
    :persistent_term.put({__MODULE__, :mock_state}, :org_limit)
    :ok
  end

  defp apply_mock_state(:no_limit) do
    :persistent_term.erase({__MODULE__, :mock_state})
    :ok
  rescue
    # erase/1 may raise if key doesn't exist in older OTP versions
    _ -> :ok
  end

  @doc """
  Read the currently active mock state (or `nil` if none).

  Used by `ClaudeCode.Services.PolicyLimits` in dev mode to inject mock data.
  """
  @spec current_mock_state() :: limit_state() | nil
  def current_mock_state do
    :persistent_term.get({__MODULE__, :mock_state}, nil)
  rescue
    _ -> nil
  end
end
