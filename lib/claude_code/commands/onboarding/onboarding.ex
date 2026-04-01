defmodule ClaudeCode.Commands.Onboarding do
  @moduledoc """
  First-run onboarding flow command — disabled stub.

  Ported from: src/commands/onboarding/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  The onboarding flow is triggered automatically by the REPL on first
  startup (`hasCompletedOnboarding == null`) and is not a user-invocable
  slash command. This module retains the command slot and exposes the
  onboarding state-management helpers used by the boot sequence.
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "onboarding"
  def description, do: "First-run onboarding"
  def enabled?, do: false
  def hidden?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Onboarding state
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Return `true` when the user has not yet completed onboarding.

  `nil` (never started) and `false` both indicate onboarding is needed.
  `true` means it has already been completed.
  """
  @spec onboarding_needed?() :: boolean()
  def onboarding_needed? do
    config = ClaudeCode.Utils.Config.get_global_config()
    Map.get(config, :has_completed_onboarding) != true
  end

  @doc """
  Mark onboarding as complete in the global config.
  """
  @spec mark_complete() :: :ok | {:error, term()}
  def mark_complete do
    ClaudeCode.Utils.Config.save_global_config(fn config ->
      Map.put(config, :has_completed_onboarding, true)
    end)
  end

  @doc """
  Increment the startup counter in the global config.

  Called on every session start to track how many times the user has run
  Claude Code. This counter is used by tips, rate-limit notices, and A/B
  experiment targeting.
  """
  @spec increment_startup_count() :: :ok | {:error, term()}
  def increment_startup_count do
    ClaudeCode.Utils.Config.save_global_config(fn config ->
      count = Map.get(config, :num_startups, 0)
      Map.put(config, :num_startups, count + 1)
    end)
  end

  @doc """
  Return the number of times Claude Code has been started.
  """
  @spec startup_count() :: non_neg_integer()
  def startup_count do
    config = ClaudeCode.Utils.Config.get_global_config()
    Map.get(config, :num_startups, 0)
  end

  @doc """
  Return `true` if this is the very first run (startup count is 0 or 1
  and onboarding has not been completed).
  """
  @spec first_run?() :: boolean()
  def first_run? do
    startup_count() <= 1 and onboarding_needed?()
  end
end
