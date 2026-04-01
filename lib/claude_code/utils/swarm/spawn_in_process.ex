defmodule ClaudeCode.Utils.Swarm.SpawnInProcess do
  @moduledoc """
  In-process teammate spawning.

  Ported from: src/utils/swarm/spawnInProcess.ts

  ## Overview

  Creates and registers an in-process teammate task.  Unlike process-based
  teammates (tmux / iTerm2), in-process teammates run in the same BEAM VM
  using `Task` + process dictionary for context isolation (mirroring
  `AsyncLocalStorage` in the TypeScript source).

  ## Responsibilities

  1. Create a teammate context (agent ID, name, team, colour, plan mode).
  2. Spawn a supervised `Task` linked to the teammate lifecycle.
  3. Register the task reference in the ETS spawn registry.
  4. Return a `spawn_output` map with `success`, `agent_id`, `task_pid`.

  ## Agent execution loop

  The actual agent execution loop (`inProcessRunner.ts`) integrates with the
  full Claude Code agent layer — runAgent, plan-mode approval, compaction,
  Perfetto tracing, etc.  In this Elixir port that layer is stubbed.  Wire it
  to the real agent execution module when it is ported.

  ## `kill_in_process_teammate_by_agent_id/1`

  Force-kills a running teammate `Task` via `Task.shutdown/2` and removes its
  entry from the registry.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.TeamHelpers

  @ets_table :claude_spawn_in_process_registry

  @type spawn_config :: %{
          required(:name) => String.t(),
          required(:team_name) => String.t(),
          required(:prompt) => String.t(),
          optional(:color) => String.t() | nil,
          optional(:plan_mode_required) => boolean(),
          optional(:model) => String.t() | nil
        }

  @type spawn_context :: %{
          optional(:set_app_state) => (any() -> any()),
          optional(:tool_use_id) => String.t() | nil
        }

  @type spawn_output :: %{
          required(:success) => boolean(),
          required(:agent_id) => String.t(),
          optional(:task_pid) => pid() | nil,
          optional(:error) => String.t()
        }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Spawn an in-process teammate.

  Creates a supervised Task that will run the teammate agent loop (stubbed)
  and registers it in the ETS spawn registry.
  """
  @spec spawn_in_process_teammate(spawn_config(), spawn_context()) :: spawn_output()
  def spawn_in_process_teammate(config, _context) do
    %{name: name, team_name: team_name, prompt: prompt} = config
    agent_id = "#{name}@#{team_name}"

    Logger.debug("[SpawnInProcess] Spawning #{agent_id}")

    try do
      task_pid =
        spawn(fn ->
          Logger.debug("[SpawnInProcess] In-process teammate #{agent_id} started")

          # Placeholder: real implementation calls the agent execution loop here.
          # Wire to ClaudeCode.Agent.run/2 (or equivalent) when available.
          #
          # The TypeScript source calls:
          #   startInProcessTeammate({ identity, taskId, prompt, teammateContext, ... })
          # which runs inside runWithTeammateContext() and drives the full agent loop.
          Logger.debug("[SpawnInProcess] Teammate #{agent_id} received prompt: #{String.slice(prompt, 0, 50)}...")
          # Block until terminated
          receive do
            :shutdown -> Logger.debug("[SpawnInProcess] Teammate #{agent_id} shutting down")
          end
        end)

      ensure_table()
      :ets.insert(@ets_table, {agent_id, %{pid: task_pid, team_name: team_name, status: :running}})

      Logger.debug("[SpawnInProcess] Registered #{agent_id} in spawn registry (pid=#{inspect(task_pid)})")

      %{success: true, agent_id: agent_id, task_pid: task_pid}
    rescue
      e ->
        msg = Exception.message(e)
        Logger.debug("[SpawnInProcess] Failed to spawn #{agent_id}: #{msg}")
        %{success: false, agent_id: agent_id, error: msg}
    end
  end

  @doc """
  Force-kill a running in-process teammate by agent ID.

  Sends a `:shutdown` message (giving the process a chance to clean up),
  then forces exit.  Removes the entry from the registry.
  """
  @spec kill_in_process_teammate_by_agent_id(String.t()) :: boolean()
  def kill_in_process_teammate_by_agent_id(agent_id) do
    ensure_table()

    case :ets.lookup(@ets_table, agent_id) do
      [{_, %{pid: pid, team_name: team_name}}] ->
        Logger.debug("[SpawnInProcess] Killing #{agent_id} (pid=#{inspect(pid)})")

        send(pid, :shutdown)
        # Give the process 500ms to shut down gracefully, then force-kill
        Process.sleep(100)

        if Process.alive?(pid) do
          Process.exit(pid, :kill)
        end

        :ets.delete(@ets_table, agent_id)

        # Remove from team file
        TeamHelpers.remove_member_by_agent_id(team_name, agent_id)

        Logger.debug("[SpawnInProcess] Killed #{agent_id}")
        true

      [] ->
        Logger.debug("[SpawnInProcess] kill: #{agent_id} not found in registry")
        false
    end
  end

  @doc """
  Return true if the in-process teammate is still registered and its process
  is alive.
  """
  @spec is_teammate_active?(String.t()) :: boolean()
  def is_teammate_active?(agent_id) do
    ensure_table()

    case :ets.lookup(@ets_table, agent_id) do
      [{_, %{pid: pid, status: :running}}] -> Process.alive?(pid)
      _ -> false
    end
  end

  @doc "Clear the spawn registry. Used in tests."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined -> :ets.new(@ets_table, [:named_table, :public, :set])
      _ -> :ok
    end
  rescue
    _ -> :ok
  end
end
