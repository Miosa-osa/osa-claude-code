defmodule ClaudeCode.Utils.Swarm.TeamFile do
  @moduledoc """
  TeamFile struct and persistence helpers.

  Ported from: src/utils/swarm/teamHelpers.ts

  The TeamFile is the persistent record of a running (or recently completed)
  team.  It lives at:

  ```
  ~/.claude/teams/<sanitized-team-name>/config.json
  ```

  Both in-process agents and external (tmux/iTerm2) agents read this file to
  discover team membership, the lead agent's session ID, and per-member state
  (active/idle, cwd, backend type).

  ## Struct fields

  | Field | Type | Purpose |
  |---|---|---|
  | `name` | `String.t()` | Human-readable team name |
  | `description` | `String.t() \| nil` | Optional purpose/description |
  | `created_at` | `integer()` | Unix epoch ms |
  | `lead_agent_id` | `String.t()` | `"team-lead@<team>"` |
  | `lead_session_id` | `String.t() \| nil` | Actual session UUID of the leader |
  | `members` | `[member()]` | Flat roster (leader + teammates) |
  | `team_allowed_paths` | `[allowed_path()]` | Paths all members can edit without prompting |
  """

  @type backend_type :: String.t()

  @type member :: %{
          required(:agent_id) => String.t(),
          required(:name) => String.t(),
          optional(:agent_type) => String.t(),
          optional(:model) => String.t(),
          optional(:prompt) => String.t(),
          optional(:color) => String.t(),
          optional(:plan_mode_required) => boolean(),
          required(:joined_at) => integer(),
          required(:tmux_pane_id) => String.t(),
          required(:cwd) => String.t(),
          optional(:worktree_path) => String.t(),
          optional(:session_id) => String.t(),
          required(:subscriptions) => [String.t()],
          optional(:backend_type) => backend_type(),
          optional(:is_active) => boolean(),
          optional(:mode) => atom()
        }

  @type allowed_path :: %{
          required(:path) => String.t(),
          required(:tool_name) => String.t(),
          required(:added_by) => String.t(),
          required(:added_at) => integer()
        }

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t() | nil,
          created_at: integer(),
          lead_agent_id: String.t(),
          lead_session_id: String.t() | nil,
          members: [member()],
          team_allowed_paths: [allowed_path()]
        }

  defstruct [
    :name,
    :lead_agent_id,
    :lead_session_id,
    description: nil,
    created_at: 0,
    members: [],
    team_allowed_paths: []
  ]

  # ── Path helpers ───────────────────────────────────────────────────────────

  @doc "Return the directory for a team."
  @spec dir(String.t()) :: String.t()
  def dir(team_name) do
    Path.join(teams_base(), sanitize(team_name))
  end

  @doc "Return the path to a team's config.json."
  @spec path(String.t()) :: String.t()
  def path(team_name) do
    Path.join(dir(team_name), "config.json")
  end

  @doc "Return true if a team config file exists."
  @spec exists?(String.t()) :: boolean()
  def exists?(team_name) do
    File.regular?(path(team_name))
  end

  # ── CRUD ───────────────────────────────────────────────────────────────────

  @doc "Read a team file synchronously; returns nil on any error."
  @spec read(String.t()) :: t() | nil
  def read(team_name) do
    team_path = path(team_name)

    case File.read(team_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, map} -> from_map(map)
          _ -> nil
        end

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        require Logger
        Logger.warning("[TeamFile] Failed to read #{team_path}: #{reason}")
        nil
    end
  end

  @doc "Write a team file atomically (write → rename)."
  @spec write(t()) :: :ok | {:error, term()}
  def write(%__MODULE__{} = team_file) do
    team_dir = dir(team_file.name)

    with :ok <- File.mkdir_p(team_dir),
         {:ok, json} <- Jason.encode(to_map(team_file)) do
      tmp = path(team_file.name) <> ".tmp"

      case File.write(tmp, json) do
        :ok -> File.rename(tmp, path(team_file.name))
        err -> err
      end
    end
  end

  @doc """
  Remove a member by agent ID from the team file.
  No-op if the member is not found or the file does not exist.
  """
  @spec remove_member(String.t(), String.t()) :: :ok
  def remove_member(team_name, agent_id) do
    case read(team_name) do
      nil ->
        :ok

      team_file ->
        updated = %{team_file | members: Enum.reject(team_file.members, &(&1.agent_id == agent_id))}
        write(updated)
        :ok
    end
  end

  @doc """
  Mark a member as active or idle.
  """
  @spec set_member_active(String.t(), String.t(), boolean()) :: :ok
  def set_member_active(team_name, member_name, active?) do
    case read(team_name) do
      nil ->
        :ok

      team_file ->
        updated_members =
          Enum.map(team_file.members, fn member ->
            if member.name == member_name do
              Map.put(member, :is_active, active?)
            else
              member
            end
          end)

        write(%{team_file | members: updated_members})
        :ok
    end
  end

  @doc """
  Remove all directories associated with a team.
  """
  @spec cleanup_directories(String.t()) :: :ok | {:error, term()}
  def cleanup_directories(team_name) do
    team_dir = dir(team_name)

    case File.rm_rf(team_dir) do
      {:ok, _} -> :ok
      {:error, reason, path} -> {:error, "Failed to remove #{path}: #{reason}"}
    end
  end

  # ── Serialisation ──────────────────────────────────────────────────────────

  @doc false
  def from_map(map) do
    %__MODULE__{
      name: Map.get(map, "name", ""),
      description: Map.get(map, "description"),
      created_at: Map.get(map, "createdAt", 0),
      lead_agent_id: Map.get(map, "leadAgentId", ""),
      lead_session_id: Map.get(map, "leadSessionId"),
      members: (Map.get(map, "members") || []) |> Enum.map(&member_from_map/1),
      team_allowed_paths: (Map.get(map, "teamAllowedPaths") || []) |> Enum.map(&allowed_path_from_map/1)
    }
  end

  @doc false
  def to_map(%__MODULE__{} = tf) do
    %{
      "name" => tf.name,
      "description" => tf.description,
      "createdAt" => tf.created_at,
      "leadAgentId" => tf.lead_agent_id,
      "leadSessionId" => tf.lead_session_id,
      "members" => Enum.map(tf.members, &member_to_map/1),
      "teamAllowedPaths" => Enum.map(tf.team_allowed_paths, &allowed_path_to_map/1)
    }
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp member_from_map(m) do
    %{
      agent_id: Map.get(m, "agentId", ""),
      name: Map.get(m, "name", ""),
      agent_type: Map.get(m, "agentType"),
      model: Map.get(m, "model"),
      prompt: Map.get(m, "prompt"),
      color: Map.get(m, "color"),
      plan_mode_required: Map.get(m, "planModeRequired", false),
      joined_at: Map.get(m, "joinedAt", 0),
      tmux_pane_id: Map.get(m, "tmuxPaneId", ""),
      cwd: Map.get(m, "cwd", ""),
      worktree_path: Map.get(m, "worktreePath"),
      session_id: Map.get(m, "sessionId"),
      subscriptions: Map.get(m, "subscriptions", []),
      backend_type: Map.get(m, "backendType"),
      is_active: Map.get(m, "isActive"),
      mode: parse_mode(Map.get(m, "mode"))
    }
  end

  defp member_to_map(m) do
    %{
      "agentId" => m.agent_id,
      "name" => m.name,
      "agentType" => Map.get(m, :agent_type),
      "model" => Map.get(m, :model),
      "prompt" => Map.get(m, :prompt),
      "color" => Map.get(m, :color),
      "planModeRequired" => Map.get(m, :plan_mode_required, false),
      "joinedAt" => m.joined_at,
      "tmuxPaneId" => m.tmux_pane_id,
      "cwd" => m.cwd,
      "worktreePath" => Map.get(m, :worktree_path),
      "sessionId" => Map.get(m, :session_id),
      "subscriptions" => Map.get(m, :subscriptions, []),
      "backendType" => Map.get(m, :backend_type),
      "isActive" => Map.get(m, :is_active),
      "mode" => mode_to_string(Map.get(m, :mode))
    }
  end

  defp allowed_path_from_map(ap) do
    %{
      path: Map.get(ap, "path", ""),
      tool_name: Map.get(ap, "toolName", ""),
      added_by: Map.get(ap, "addedBy", ""),
      added_at: Map.get(ap, "addedAt", 0)
    }
  end

  defp allowed_path_to_map(ap) do
    %{
      "path" => ap.path,
      "toolName" => ap.tool_name,
      "addedBy" => ap.added_by,
      "addedAt" => ap.added_at
    }
  end

  defp parse_mode("default"), do: :default
  defp parse_mode("plan"), do: :plan
  defp parse_mode("acceptEdits"), do: :accept_edits
  defp parse_mode("bypassPermissions"), do: :bypass_permissions
  defp parse_mode(_), do: nil

  defp mode_to_string(:default), do: "default"
  defp mode_to_string(:plan), do: "plan"
  defp mode_to_string(:accept_edits), do: "acceptEdits"
  defp mode_to_string(:bypass_permissions), do: "bypassPermissions"
  defp mode_to_string(nil), do: nil
  defp mode_to_string(other), do: Atom.to_string(other)

  defp sanitize(name) do
    name
    |> String.replace(~r/[^a-zA-Z0-9]/, "-")
    |> String.downcase()
  end

  defp teams_base do
    home = System.get_env("HOME", "/tmp")
    Path.join([home, ".claude", "teams"])
  end
end
