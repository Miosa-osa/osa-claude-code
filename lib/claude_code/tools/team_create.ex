defmodule ClaudeCode.Tools.TeamCreate do
  @moduledoc """
  TeamCreateTool — create a named multi-agent team (swarm).

  Ported from: src/tools/TeamCreateTool/TeamCreateTool.ts

  ## What this does

  Creates a new team record that lets the calling agent act as team lead and
  spawn teammates (via the Agent tool's `name:` parameter).  The team is
  backed by a `TeamFile` on disk so that both in-process agents and external
  (tmux/iTerm2) agents can discover each other.

  Key differences from the TypeScript source:

  - In-process registry: team membership is tracked in both the TeamFile *and*
    in `ClaudeCode.Utils.Swarm.Swarm` (ETS table) to avoid disk reads on the
    hot path.
  - No `setAppState` callback pattern: state is updated in
    `ClaudeCode.State.Store` via `update/2`.
  - Team name uniqueness is handled deterministically (slug collision → new slug).

  ## Team lifecycle

  ```
  TeamCreate → creates TeamFile, registers in Store → returns lead_agent_id
  Agent tool (with name:) → spawns teammates into the team
  SendMessage → routes between teammates
  TeamDelete → stops all active members, removes TeamFile + task dirs
  ```

  ## One team per leader

  A session can only lead one team at a time.  Attempting to create a second
  team while one is active raises an error — use `TeamDelete` first.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.State.Store, as: AppState
  alias ClaudeCode.Utils.Swarm.Swarm
  alias ClaudeCode.Utils.Swarm.TeamFile

  require Logger

  @team_create_tool_name "TeamCreate"
  @team_lead_name "team-lead"

  # ── Tool metadata ──────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: @team_create_tool_name

  @impl ClaudeCode.Tool
  def description, do: "Create a new multi-agent team for coordinating parallel agent work"

  @impl ClaudeCode.Tool
  def search_hint, do: "create a multi-agent swarm team"

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: 100_000

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: false

  @impl ClaudeCode.Tool
  def destructive?(_), do: false

  # ── Input schema ───────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "team_name" => %{
          "type" => "string",
          "description" => "Name for the new team to create."
        },
        "description" => %{
          "type" => "string",
          "description" => "Optional team description / purpose."
        },
        "agent_type" => %{
          "type" => "string",
          "description" =>
            "Type/role of the team lead (e.g., \"researcher\", \"orchestrator\"). " <>
              "Used for team file and inter-agent coordination."
        }
      },
      "required" => ["team_name"]
    }
  end

  # ── Validation ─────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(%{"team_name" => name}, _context)
      when is_binary(name) and byte_size(name) == 0 do
    {:error, "team_name is required for TeamCreate", 9}
  end

  def validate_input(%{"team_name" => name}, _context) when not is_binary(name) do
    {:error, "team_name must be a string", 9}
  end

  def validate_input(_params, _context), do: :ok

  # ── Execution ─────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def execute(params, context) do
    team_name = Map.fetch!(params, "team_name")
    description = Map.get(params, "description")
    agent_type = Map.get(params, "agent_type", @team_lead_name)

    # Block creation of a second team for the same leader.
    case get_existing_team(context) do
      {:some, existing} ->
        {:error,
         "Already leading team \"#{existing}\". A leader can only manage one team at a time. " <>
           "Use TeamDelete to end the current team before creating a new one."}

      :none ->
        do_create_team(team_name, description, agent_type, context)
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp do_create_team(requested_name, description, agent_type, context) do
    # If a team by this name already exists, generate a unique slug.
    final_name =
      if TeamFile.exists?(requested_name) do
        generate_unique_name()
      else
        requested_name
      end

    lead_agent_id = format_agent_id(@team_lead_name, final_name)
    working_dir = Map.get(context, :working_directory, File.cwd!())
    session_id = get_session_id(context)
    model = get_current_model(context)

    team_record = %TeamFile{
      name: final_name,
      description: description,
      created_at: System.system_time(:millisecond),
      lead_agent_id: lead_agent_id,
      lead_session_id: session_id,
      members: [
        %{
          agent_id: lead_agent_id,
          name: @team_lead_name,
          agent_type: agent_type,
          model: model,
          joined_at: System.system_time(:millisecond),
          tmux_pane_id: "",
          cwd: working_dir,
          subscriptions: []
        }
      ]
    }

    case TeamFile.write(team_record) do
      :ok ->
        # Register the team in the in-process Swarm coordinator.
        :ok = Swarm.register_team(final_name, team_record)

        # Track the team for session-end cleanup so it does not linger on disk
        # after the Elixir node stops (mirrors registerTeamForSessionCleanup in TS).
        ClaudeCode.Utils.Swarm.SessionCleanup.register(final_name)

        # Update AppState with team context.
        AppState.update(fn state ->
          Map.put(state, :team_context, %{
            team_name: final_name,
            team_file_path: TeamFile.path(final_name),
            lead_agent_id: lead_agent_id,
            teammates: %{
              lead_agent_id => %{
                name: @team_lead_name,
                agent_type: agent_type,
                cwd: working_dir,
                spawned_at: System.system_time(:millisecond)
              }
            }
          })
        end)

        Logger.info("[TeamCreate] Created team \"#{final_name}\" with lead #{lead_agent_id}")

        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "team_name" => final_name,
           "team_file_path" => TeamFile.path(final_name),
           "lead_agent_id" => lead_agent_id
         })}

      {:error, reason} ->
        {:error, "Failed to create team file: #{inspect(reason)}"}
    end
  end

  defp get_existing_team(context) do
    case get_in(context, [:options, :team_context, :team_name]) do
      nil ->
        app_state = AppState.get()

        case get_in(app_state, [:team_context, :team_name]) do
          nil -> :none
          name -> {:some, name}
        end

      name ->
        {:some, name}
    end
  end

  defp format_agent_id(name, team_name) do
    safe_name = String.replace(name, "@", "-")
    safe_team = String.replace(team_name, "@", "-")
    "#{safe_name}@#{safe_team}"
  end

  defp generate_unique_name do
    words = ~w[alpha beta gamma delta epsilon zeta eta theta iota kappa]
    :rand.seed(:exsss, :os.timestamp())
    w1 = Enum.random(words)
    w2 = Enum.random(words)
    "#{w1}-#{w2}"
  end

  defp get_session_id(context) do
    get_in(context, [:options, :session_id]) || generate_id()
  end

  defp get_current_model(context) do
    get_in(context, [:options, :model]) || "claude-sonnet-4-5"
  end

  defp generate_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
