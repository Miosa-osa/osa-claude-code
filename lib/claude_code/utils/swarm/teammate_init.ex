defmodule ClaudeCode.Utils.Swarm.TeammateInit do
  @moduledoc """
  Initialization logic for teammates running inside a swarm.

  Ported from: src/utils/swarm/teammateInit.ts

  ## Responsibilities

  1. Apply team-wide allowed paths from the team file into the teammate's
     permission context.
  2. Register a stop hook so the leader is notified via mailbox when this
     teammate finishes its current turn (idle notification).

  In Elixir, the TypeScript `addFunctionHook` / `Stop` concept maps to a
  post-turn callback that the `Agent.Server` calls after each query loop
  completes.

  The leader is notified by writing an idle notification to its mailbox via
  `ClaudeCode.Utils.Swarm.TeammateMailbox`.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.TeamFile
  alias ClaudeCode.Utils.Swarm.TeammateMailbox

  # ── Types ──────────────────────────────────────────────────────────────────

  @type team_info :: %{
          team_name: String.t(),
          agent_id: String.t(),
          agent_name: String.t()
        }

  @type permission_update :: %{
          type: :add_rules,
          rules: [%{tool_name: String.t(), rule_content: String.t()}],
          behavior: :allow,
          destination: :session
        }

  @type init_result :: %{
          allowed_paths_applied: non_neg_integer(),
          idle_hook_registered: boolean(),
          lead_agent_name: String.t() | nil
        }

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Initialize hooks for a teammate running in a swarm.

  Returns a result map indicating what was applied.

  ## Parameters

  - `team_info` — the teammate's team name, agent ID, and agent name
  - `session_id` — the current session ID (used for hook registration)

  In the Elixir port the hook is represented as a function that the
  `Agent.Server` calls after each turn completes.  The returned result
  includes the idle-notification callback for the server to register.
  """
  @spec initialize_teammate_hooks(team_info(), String.t()) ::
          {:ok, init_result(), on_idle_fn :: (list() -> :ok)} | {:error, String.t()}
  def initialize_teammate_hooks(team_info, _session_id) do
    %{team_name: team_name, agent_id: agent_id, agent_name: agent_name} = team_info

    case TeamFile.read(team_name) do
      nil ->
        Logger.debug("[TeammateInit] Team file not found for team: #{team_name}")
        {:error, "Team file not found for team: #{team_name}"}

      team_file ->
        lead_agent_id = team_file.lead_agent_id

        # Build permission updates for team-wide allowed paths
        permission_updates = build_permission_updates(team_file)

        # Find the leader's name
        lead_member = Enum.find(team_file.members, &(&1.agent_id == lead_agent_id))
        lead_agent_name = (lead_member && lead_member.name) || "team-lead"

        # Don't register stop hook if this agent is the leader
        if agent_id == lead_agent_id do
          Logger.debug("[TeammateInit] This agent is the team leader — skipping idle hook")

          result = %{
            allowed_paths_applied: length(permission_updates),
            idle_hook_registered: false,
            lead_agent_name: lead_agent_name
          }

          no_op = fn _messages -> :ok end
          {:ok, result, no_op}
        else
          Logger.debug(
            "[TeammateInit] Registering stop hook for #{agent_name} to notify leader #{lead_agent_name}"
          )

          # Build the on_idle callback
          on_idle_fn = build_on_idle_fn(agent_name, lead_agent_name, team_name)

          result = %{
            allowed_paths_applied: length(permission_updates),
            idle_hook_registered: true,
            lead_agent_name: lead_agent_name
          }

          {:ok, result, on_idle_fn}
        end
    end
  end

  @doc """
  Build a list of permission update structs from team-wide allowed paths.

  These should be applied to the teammate's tool permission context before
  the first turn executes.
  """
  @spec build_permission_updates(TeamFile.t()) :: [permission_update()]
  def build_permission_updates(%TeamFile{team_allowed_paths: nil}), do: []
  def build_permission_updates(%TeamFile{team_allowed_paths: []}), do: []

  def build_permission_updates(%TeamFile{team_allowed_paths: allowed_paths}) do
    Logger.debug("[TeammateInit] Found #{length(allowed_paths)} team-wide allowed path(s)")

    Enum.map(allowed_paths, fn allowed_path ->
      # For absolute paths, prepend / to create //path/** pattern
      # For relative paths, use path/**
      rule_content =
        if String.starts_with?(allowed_path.path, "/") do
          "/#{allowed_path.path}/**"
        else
          "#{allowed_path.path}/**"
        end

      Logger.debug(
        "[TeammateInit] Applying team permission: #{allowed_path.tool_name} allowed in #{allowed_path.path} (rule: #{rule_content})"
      )

      %{
        type: :add_rules,
        rules: [%{tool_name: allowed_path.tool_name, rule_content: rule_content}],
        behavior: :allow,
        destination: :session
      }
    end)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp build_on_idle_fn(agent_name, lead_agent_name, team_name) do
    fn _messages ->
      # Mark this teammate as idle in the team config (fire and forget)
      Task.start(fn ->
        ClaudeCode.Utils.Swarm.TeamHelpers.set_member_active(team_name, agent_name, false)
      end)

      # Send idle notification to the team leader
      notification =
        TeammateMailbox.idle_notification(agent_name,
          idle_reason: "available",
          summary: nil
        )

      color = System.get_env("CLAUDE_CODE_AGENT_COLOR")

      result =
        TeammateMailbox.write_structured(lead_agent_name, agent_name, notification, team_name)

      case result do
        :ok ->
          Logger.debug("[TeammateInit] Sent idle notification to leader #{lead_agent_name}")

        {:error, reason} ->
          Logger.warning(
            "[TeammateInit] Failed to send idle notification to #{lead_agent_name}: #{inspect(reason)}"
          )
      end

      _ = color
      :ok
    end
  end
end
