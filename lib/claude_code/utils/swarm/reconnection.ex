defmodule ClaudeCode.Utils.Swarm.Reconnection do
  @moduledoc """
  Swarm reconnection — compute and restore teammate context.

  Ported from: src/utils/swarm/reconnection.ts

  ## Overview

  When Claude Code starts as a teammate (fresh spawn or session resume),
  this module builds the `team_context` map that the agent uses throughout
  its lifetime.

  **Fresh spawn** — the CLI args carry `--agent-id`, `--agent-name`, and
  `--team-name`.  `compute_initial_team_context/1` reads the team file and
  returns the full context.

  **Resumed session** — the team name and agent name are stored in the
  transcript.  `initialize_teammate_context_from_session/3` accepts them
  directly and reconstructs the context.

  ## Context structure

  ```elixir
  %{
    team_name:      "my-team",
    team_file_path: "/home/user/.claude/teams/my-team/config.json",
    lead_agent_id:  "team-lead@my-team",
    self_agent_id:  "researcher@my-team",   # nil for leader
    self_agent_name: "researcher",
    is_leader:      false,
    teammates:      %{}   # populated lazily at runtime
  }
  ```
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.TeamFile
  alias ClaudeCode.Utils.Swarm.TeamHelpers

  @type team_context :: %{
          team_name: String.t(),
          team_file_path: String.t(),
          lead_agent_id: String.t(),
          self_agent_id: String.t() | nil,
          self_agent_name: String.t(),
          is_leader: boolean(),
          teammates: map()
        }

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Compute the initial team context from process environment.

  Reads environment variables set by the parent spawner:
  - `CLAUDE_CODE_TEAM_NAME`
  - `CLAUDE_CODE_AGENT_NAME`
  - `CLAUDE_CODE_AGENT_ID`

  Returns `nil` if no teammate context is set (not running as a teammate).
  """
  @spec compute_initial_team_context() :: team_context() | nil
  def compute_initial_team_context do
    team_name = System.get_env("CLAUDE_CODE_TEAM_NAME")
    agent_name = System.get_env("CLAUDE_CODE_AGENT_NAME")
    agent_id = System.get_env("CLAUDE_CODE_AGENT_ID")

    if is_nil(team_name) || is_nil(agent_name) do
      Logger.debug(
        "[Reconnection] compute_initial_team_context: No teammate context set (not a teammate)"
      )

      nil
    else
      case TeamFile.read(team_name) do
        nil ->
          Logger.error(
            "[Reconnection] Could not read team file for #{team_name} — aborting context computation"
          )

          nil

        team_file ->
          team_file_path = TeamHelpers.get_team_file_path(team_name)
          is_leader = is_nil(agent_id)

          Logger.debug(
            "[Reconnection] Computed initial team context for #{if is_leader, do: "leader", else: "teammate #{agent_name}"} in team #{team_name}"
          )

          %{
            team_name: team_name,
            team_file_path: team_file_path,
            lead_agent_id: team_file.lead_agent_id,
            self_agent_id: agent_id,
            self_agent_name: agent_name,
            is_leader: is_leader,
            teammates: %{}
          }
      end
    end
  end

  @doc """
  Initialize teammate context from a resumed session.

  Called when resuming a session that has `team_name` and `agent_name` stored
  in the transcript.  Returns the reconstructed `team_context` map, or nil
  if the team file can no longer be found.
  """
  @spec initialize_teammate_context_from_session(String.t(), String.t()) ::
          team_context() | nil
  def initialize_teammate_context_from_session(team_name, agent_name) do
    case TeamFile.read(team_name) do
      nil ->
        Logger.error(
          "[Reconnection] Could not read team file for #{team_name} (agent: #{agent_name})"
        )

        nil

      team_file ->
        # Find the member in the team file to get their agentId
        member = Enum.find(team_file.members, &(&1.name == agent_name))

        unless member do
          Logger.debug(
            "[Reconnection] Member #{agent_name} not found in team #{team_name} — may have been removed"
          )
        end

        agent_id = member && member.agent_id
        team_file_path = TeamHelpers.get_team_file_path(team_name)

        context = %{
          team_name: team_name,
          team_file_path: team_file_path,
          lead_agent_id: team_file.lead_agent_id,
          self_agent_id: agent_id,
          self_agent_name: agent_name,
          is_leader: false,
          teammates: %{}
        }

        Logger.debug(
          "[Reconnection] Initialized agent context from session for #{agent_name} in team #{team_name}"
        )

        context
    end
  end
end
