defmodule ClaudeCode.Utils.Swarm.Swarm do
  @moduledoc """
  Swarm coordinator — in-process multi-agent team management.

  Ported from: src/utils/swarm/ (multiple files)

  ## Overview

  In the TypeScript source, swarm coordination is split across filesystem
  operations (team config.json), tmux pane management, and in-process
  `AsyncLocalStorage` context.  In Elixir, all of that is replaced by:

  - An ETS table for fast in-process team lookups.
  - `ClaudeCode.AgentRegistry` (a `Registry`) for pid/agent-id mapping.
  - `DynamicSupervisor` for teammate lifecycle management.
  - `ClaudeCode.Utils.Swarm.TeamFile` for the persistent config.json format
    (needed for cross-process and tmux teammates).

  ## Public API

  | Function | Purpose |
  |---|---|
  | `start_swarm/2` | Create a team and spawn an initial set of teammates |
  | `spawn_teammate/2` | Add a single teammate to an existing team |
  | `list_teammates/1` | List running teammates for a team |
  | `register_team/2` | Record a team in the ETS registry |
  | `deregister_team/1` | Remove a team from the ETS registry |
  | `get_team/1` | Look up a team record |

  ## Spawn modes

  `spawn_teammate/2` creates an `Agent.Server` under `Agent.Supervisor`.
  The server is registered in `AgentRegistry` both by its ID and by
  `"name:<teammate_name>"` so `SendMessage` can route to it efficiently.

  ## Permission sync

  Teammates inherit the leader's `always_allow_rules` so approved tool
  permissions automatically propagate.  Per the TypeScript source, the full
  `ToolPermissionContext` is passed as `parent_context` when spawning so the
  teammate's `Agent.Server` can build a correct engine config.

  ## Teammate initialization

  After spawning, each teammate receives its initial prompt as the first
  query-loop message.  If `plan_mode_required` is true the server is
  configured with `permission_mode: :plan` so it requests plan approval
  before executing destructive tools.
  """

  use GenServer

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.Utils.Swarm.TeamFile

  require Logger

  @ets_table :claude_code_swarm_registry

  # ── Types ─────────────────────────────────────────────────────────────────

  @type team_name :: String.t()
  @type agent_name :: String.t()
  @type agent_id :: String.t()

  @type teammate_config :: %{
          required(:name) => agent_name(),
          required(:prompt) => String.t(),
          required(:team_name) => team_name(),
          optional(:model) => String.t() | nil,
          optional(:permission_mode) => atom(),
          optional(:plan_mode_required) => boolean(),
          optional(:cwd) => String.t(),
          optional(:agent_type) => String.t(),
          optional(:color) => String.t()
        }

  @type swarm_config :: %{
          required(:team_name) => team_name(),
          required(:teammates) => [teammate_config()],
          optional(:working_directory) => String.t(),
          optional(:parent_context) => map()
        }

  @type spawn_result :: %{
          success: boolean(),
          agent_id: agent_id(),
          name: agent_name(),
          error: String.t() | nil
        }

  # ── OTP start ────────────────────────────────────────────────────────────

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Create a team and spawn the provided set of teammates in parallel.

  Returns a map of `name → spawn_result` for each teammate.  Teammates that
  fail to spawn are recorded with `success: false` — the team itself is still
  created.

  ## Example

      Swarm.start_swarm(%{
        team_name: "my-team",
        teammates: [
          %{name: "researcher", prompt: "Research X and report back", team_name: "my-team"},
          %{name: "writer",     prompt: "Write a report based on research", team_name: "my-team"}
        ],
        working_directory: "/home/user/project"
      }, parent_context)
  """
  @spec start_swarm(swarm_config(), map()) :: {:ok, %{String.t() => spawn_result()}} | {:error, term()}
  def start_swarm(config, parent_context \\ %{}) do
    GenServer.call(__MODULE__, {:start_swarm, config, parent_context}, :infinity)
  end

  @doc """
  Spawn a single teammate into an existing team.

  The team must already exist (created via `TeamCreate` tool or `start_swarm/2`).
  Returns a `spawn_result` map.
  """
  @spec spawn_teammate(teammate_config(), map()) :: {:ok, spawn_result()} | {:error, term()}
  def spawn_teammate(config, parent_context \\ %{}) do
    GenServer.call(__MODULE__, {:spawn_teammate, config, parent_context}, :infinity)
  end

  @doc """
  Return all running teammate agent IDs for a given team.
  """
  @spec list_teammates(team_name()) :: [agent_id()]
  def list_teammates(team_name) do
    case :ets.lookup(@ets_table, {:team, team_name}) do
      [{_, %{teammates: teammate_ids}}] -> teammate_ids
      [] -> []
    end
  end

  @doc """
  Register a team in the in-process ETS registry.
  Called by `TeamCreate` tool after writing the TeamFile.
  """
  @spec register_team(team_name(), TeamFile.t()) :: :ok
  def register_team(team_name, team_file) do
    GenServer.call(__MODULE__, {:register_team, team_name, team_file})
  end

  @doc """
  Remove a team from the in-process ETS registry.
  Called by `TeamDelete` tool.
  """
  @spec deregister_team(team_name()) :: :ok
  def deregister_team(team_name) do
    GenServer.cast(__MODULE__, {:deregister_team, team_name})
  end

  @doc """
  Return the in-process team record or `nil` if not registered.
  """
  @spec get_team(team_name()) :: map() | nil
  def get_team(team_name) do
    case :ets.lookup(@ets_table, {:team, team_name}) do
      [{_, record}] -> record
      [] -> nil
    end
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    table = :ets.new(@ets_table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{table: table}}
  end

  @impl GenServer
  def handle_call({:start_swarm, config, parent_context}, _from, state) do
    %{team_name: team_name, teammates: teammate_configs} = config
    working_dir = Map.get(config, :working_directory, ".")

    # Ensure the team is registered (it may already exist if TeamCreate ran).
    unless get_team(team_name) do
      team_file = build_minimal_team_file(team_name, working_dir)
      :ets.insert(@ets_table, {{:team, team_name}, %{teammates: [], team_file: team_file}})
    end

    # Spawn all teammates in parallel.
    results =
      teammate_configs
      |> Task.async_stream(
        fn tc ->
          {tc.name, do_spawn_teammate(tc, parent_context)}
        end,
        timeout: 30_000,
        on_timeout: :kill_task
      )
      |> Enum.reduce(%{}, fn
        {:ok, {name, result}}, acc ->
          Map.put(acc, name, result)

        {:exit, reason}, acc ->
          Logger.error("[Swarm] Teammate spawn task exited: #{inspect(reason)}")
          acc
      end)

    {:reply, {:ok, results}, state}
  end

  def handle_call({:spawn_teammate, config, parent_context}, _from, state) do
    result = do_spawn_teammate(config, parent_context)
    {:reply, {:ok, result}, state}
  end

  def handle_call({:register_team, team_name, team_file}, _from, state) do
    :ets.insert(@ets_table, {{:team, team_name}, %{teammates: [], team_file: team_file}})
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_cast({:deregister_team, team_name}, state) do
    :ets.delete(@ets_table, {:team, team_name})
    {:noreply, state}
  end

  # ── Private: teammate spawning ─────────────────────────────────────────────

  defp do_spawn_teammate(config, parent_context) do
    name = Map.fetch!(config, :name)
    prompt = Map.fetch!(config, :prompt)
    team_name = Map.fetch!(config, :team_name)
    model = Map.get(config, :model)
    plan_mode_required = Map.get(config, :plan_mode_required, false)
    cwd = Map.get(config, :cwd, Map.get(parent_context, :working_directory, "."))
    agent_type = Map.get(config, :agent_type, name)

    permission_mode =
      cond do
        plan_mode_required -> :plan
        Map.has_key?(config, :permission_mode) -> config.permission_mode
        true -> :accept_edits
      end

    agent_id = format_agent_id(name, team_name)

    # Merge permission inheritance from parent into the agent config.
    agent_config = %{
      agent_id: agent_id,
      name: name,
      agent_type: agent_type,
      prompt: prompt,
      description: "#{name}: #{String.slice(prompt, 0, 50)}",
      model: model,
      permission_mode: permission_mode,
      working_directory: cwd,
      team_name: team_name,
      plan_mode_required: plan_mode_required,
      caller: nil,
      # Background agents never have a sync caller.
      run_in_background: true,
      parent_context: build_teammate_parent_context(parent_context, permission_mode)
    }

    case DynamicSupervisor.start_child(
           ClaudeCode.Agent.Supervisor,
           {AgentServer, agent_config}
         ) do
      {:ok, _pid} ->
        # Track the agent ID in the team's ETS record.
        update_team_members(team_name, agent_id, :add)

        # Also update the TeamFile on disk.
        add_member_to_team_file(team_name, config, agent_id, cwd)

        Logger.info("[Swarm] Spawned teammate #{name} (#{agent_id}) for team #{team_name}")

        %{
          success: true,
          agent_id: agent_id,
          name: name,
          error: nil
        }

      {:error, reason} ->
        Logger.error(
          "[Swarm] Failed to spawn teammate #{name} for team #{team_name}: #{inspect(reason)}"
        )

        %{
          success: false,
          agent_id: agent_id,
          name: name,
          error: inspect(reason)
        }
    end
  end

  # Build the parent_context that teammates receive, merging permission
  # inheritance from the leader.  Sync permission rules from leader →
  # teammate so approved tools don't require re-approval.
  defp build_teammate_parent_context(parent_context, permission_mode) do
    base_perm_ctx = Map.get(parent_context, :tool_permission_context, %{})

    # Override mode for teammate; preserve always_allow_rules.
    teammate_perm_ctx =
      base_perm_ctx
      |> Map.put(:mode, permission_mode)
      |> Map.put(:should_avoid_permission_prompts, permission_mode != :bubble)

    Map.put(parent_context, :tool_permission_context, teammate_perm_ctx)
  end

  defp update_team_members(team_name, agent_id, :add) do
    case :ets.lookup(@ets_table, {:team, team_name}) do
      [{key, record}] ->
        current = Map.get(record, :teammates, [])
        :ets.insert(@ets_table, {key, Map.put(record, :teammates, [agent_id | current])})

      [] ->
        :ets.insert(@ets_table, {{:team, team_name}, %{teammates: [agent_id]}})
    end
  end

  defp add_member_to_team_file(team_name, config, agent_id, cwd) do
    case TeamFile.read(team_name) do
      nil ->
        :ok

      team_file ->
        new_member = %{
          agent_id: agent_id,
          name: config.name,
          agent_type: Map.get(config, :agent_type, config.name),
          model: Map.get(config, :model),
          prompt: Map.get(config, :prompt),
          color: Map.get(config, :color),
          plan_mode_required: Map.get(config, :plan_mode_required, false),
          joined_at: System.system_time(:millisecond),
          tmux_pane_id: "",
          cwd: cwd,
          subscriptions: [],
          backend_type: "in-process",
          is_active: true
        }

        updated = %TeamFile{team_file | members: team_file.members ++ [new_member]}
        TeamFile.write(updated)
    end
  end

  defp build_minimal_team_file(team_name, working_dir) do
    %TeamFile{
      name: team_name,
      created_at: System.system_time(:millisecond),
      lead_agent_id: format_agent_id("team-lead", team_name),
      members: [
        %{
          agent_id: format_agent_id("team-lead", team_name),
          name: "team-lead",
          agent_type: "team-lead",
          joined_at: System.system_time(:millisecond),
          tmux_pane_id: "",
          cwd: working_dir,
          subscriptions: []
        }
      ]
    }
  end

  defp format_agent_id(name, team_name) do
    safe_name = String.replace(name, "@", "-")
    safe_team = String.replace(team_name, "@", "-")
    "#{safe_name}@#{safe_team}"
  end
end
