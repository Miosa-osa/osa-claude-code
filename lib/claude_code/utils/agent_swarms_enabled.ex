defmodule ClaudeCode.Utils.AgentSwarmsEnabled do
  @moduledoc """
  Runtime gate for the agent teams / swarm feature.

  Ported from: src/utils/agentSwarmsEnabled.ts

  ## Overview

  Centralises the single runtime check for whether agent-teams / teammate
  features are enabled.

  * **Ant (internal) builds**: always enabled.
  * **External builds**: require opt-in via either the
    `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` environment variable or the
    `--agent-teams` CLI flag, **and** the GrowthBook killswitch
    `tengu_amber_flint` must not have disabled the feature.

  In the Elixir port, the GrowthBook killswitch is replaced by an optional
  override via `:persistent_term` (defaulting to enabled).  Tests can call
  `set_killswitch_override/1` to inject a specific value.

  ## Key Functions

    * `is_agent_swarms_enabled/0` — Returns `true` when swarms are enabled.
    * `set_killswitch_override/1` — Override the killswitch for testing.
    * `clear_killswitch_override/0` — Remove the override.
  """

  alias ClaudeCode.Utils.EnvUtils

  @killswitch_key :claude_agent_swarms_killswitch_override

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns `true` when the agent teams / swarms feature is enabled.

  ### Resolution order

  1. `USER_TYPE=ant` → always `true`.
  2. Neither `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` nor `--agent-teams` set
     → `false`.
  3. Killswitch override (set via `set_killswitch_override/1`) disabled
     → `false`.
  4. Otherwise → `true`.
  """
  @spec is_agent_swarms_enabled() :: boolean()
  def is_agent_swarms_enabled do
    if System.get_env("USER_TYPE") == "ant" do
      true
    else
      opted_in =
        EnvUtils.is_env_truthy(System.get_env("CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS")) or
          "--agent-teams" in System.argv()

      if not opted_in do
        false
      else
        # Check killswitch (default: enabled)
        :persistent_term.get(@killswitch_key, true)
      end
    end
  end

  @doc """
  Overrides the GrowthBook killswitch for testing.

  Pass `false` to disable swarms regardless of environment variables.
  """
  @spec set_killswitch_override(boolean()) :: :ok
  def set_killswitch_override(enabled) when is_boolean(enabled) do
    :persistent_term.put(@killswitch_key, enabled)
    :ok
  end

  @doc "Removes the killswitch override, restoring default (enabled) behaviour."
  @spec clear_killswitch_override() :: :ok
  def clear_killswitch_override do
    :persistent_term.erase(@killswitch_key)
    :ok
  rescue
    _ -> :ok
  end
end
