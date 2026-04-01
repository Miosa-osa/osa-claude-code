defmodule ClaudeCode.Tools.TeamDelete do
  @moduledoc """
  TeamDeleteTool — disband a multi-agent team and clean up its directories.

  Ported from: src/tools/TeamDeleteTool/TeamDeleteTool.ts

  ## What this does

  1. Verifies there are no *active* (non-idle) non-lead members.
     Active members must be gracefully shut down via `SendMessage` +
     `shutdown_request` before the team can be deleted.
  2. Stops all in-process teammates that are still registered in
     `ClaudeCode.Agent.Supervisor`.
  3. Removes the team's filesystem directories (config.json, task list,
     mailbox, permission cache).
  4. Clears the `team_context` from `ClaudeCode.State.Store`.
  5. Deregisters the team from the `ClaudeCode.Utils.Swarm.Swarm` coordinator.

  ## Active vs idle members

  A member is considered *active* when its `is_active` flag in the TeamFile is
  not explicitly `false`.  Members that have finished their current task and
  sent the idle notification back to the lead are marked inactive.

  The TS source makes the same distinction — it returns an error listing any
  active members so the lead can send shutdown requests before retrying.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.AgentRegistry
  alias ClaudeCode.State.Store, as: AppState
  alias ClaudeCode.Utils.Swarm.Swarm
  alias ClaudeCode.Utils.Swarm.TeamFile

  require Logger

  @team_delete_tool_name "TeamDelete"
  @team_lead_name "team-lead"

  # ── Tool metadata ──────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: @team_delete_tool_name

  @impl ClaudeCode.Tool
  def description, do: "Clean up team and task directories when the swarm is complete"

  @impl ClaudeCode.Tool
  def search_hint, do: "disband a swarm team and clean up"

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: 100_000

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: false

  @impl ClaudeCode.Tool
  def destructive?(_), do: true

  # ── Input schema ───────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def input_schema do
    # The TypeScript source uses a strict empty object schema — no parameters.
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{}
    }
  end

  # ── Execution ─────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def execute(_params, context) do
    team_name = resolve_team_name(context)

    case team_name do
      nil ->
        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "success" => true,
           "message" => "No active team found, nothing to clean up"
         })}

      name ->
        do_delete_team(name, context)
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp do_delete_team(team_name, _context) do
    case TeamFile.read(team_name) do
      nil ->
        # Team file is gone but AppState still thinks there's a team.
        clear_app_state_team()
        Swarm.deregister_team(team_name)

        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "success" => true,
           "message" => "Team file not found; cleared stale team context.",
           "team_name" => team_name
         })}

      %ClaudeCode.Utils.Swarm.TeamFile{members: members} ->
        non_lead_members = Enum.reject(members, &(&1.name == @team_lead_name))

        # Members are active unless explicitly flagged as idle (is_active: false).
        active_members = Enum.filter(non_lead_members, &(&1[:is_active] != false))

        if active_members != [] do
          names = Enum.map_join(active_members, ", ", & &1.name)

          {:ok,
           ClaudeCode.Tool.ok_result(%{
             "success" => false,
             "message" =>
               "Cannot cleanup team with #{length(active_members)} active member(s): #{names}. " <>
                 "Use SendMessage with shutdown_request to gracefully terminate teammates first.",
             "team_name" => team_name
           })}
        else
          perform_cleanup(team_name, non_lead_members)
        end
    end
  end

  defp perform_cleanup(team_name, non_lead_members) do
    # Stop any in-process agents that are still alive.
    stop_in_process_agents(non_lead_members, team_name)

    # Remove filesystem directories.
    case TeamFile.cleanup_directories(team_name) do
      :ok ->
        Logger.info("[TeamDelete] Cleaned up team \"#{team_name}\"")

      {:error, reason} ->
        Logger.warning("[TeamDelete] Error cleaning up team dirs for #{team_name}: #{reason}")
    end

    # Deregister from the in-process swarm registry.
    Swarm.deregister_team(team_name)

    # Remove from session-end cleanup registry (already cleaned — don't retry
    # on graceful shutdown, mirrors unregisterTeamForSessionCleanup in TS).
    ClaudeCode.Utils.Swarm.SessionCleanup.unregister(team_name)

    # Clear AppState team context.
    clear_app_state_team()

    {:ok,
     ClaudeCode.Tool.ok_result(%{
       "success" => true,
       "message" => "Cleaned up directories and stopped agents for team \"#{team_name}\"",
       "team_name" => team_name
     })}
  end

  defp stop_in_process_agents(members, team_name) do
    for member <- members do
      agent_id = member.agent_id

      # Request shutdown via AgentServer if the agent is alive in-process.
      case Registry.lookup(AgentRegistry, agent_id) do
        [{_pid, _}] ->
          Logger.debug("[TeamDelete] Stopping in-process agent #{agent_id}")
          AgentServer.shutdown(agent_id)

        [] ->
          # Also try name-based lookup.
          case Registry.lookup(AgentRegistry, "name:#{member.name}") do
            [{_pid, %{agent_id: aid}}] ->
              AgentServer.shutdown(aid)

            _ ->
              :ok
          end
      end

      # Remove from team file (best-effort; directories are deleted anyway).
      TeamFile.remove_member(team_name, agent_id)
    end
  end

  defp clear_app_state_team do
    AppState.update(fn state ->
      state
      |> Map.put(:team_context, nil)
      |> update_in([:inbox], fn inbox ->
        case inbox do
          %{messages: _} -> %{messages: []}
          _ -> %{messages: []}
        end
      end)
    end)
  end

  defp resolve_team_name(context) do
    # Check context options first, then fall through to AppState.
    case get_in(context, [:options, :team_context, :team_name]) do
      nil ->
        app_state = AppState.get()
        get_in(app_state, [:team_context, :team_name])

      name ->
        name
    end
  end
end
