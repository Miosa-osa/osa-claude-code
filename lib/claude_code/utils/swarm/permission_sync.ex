defmodule ClaudeCode.Utils.Swarm.PermissionSync do
  @moduledoc """
  Synchronized permission prompts for agent swarms.

  Ported from: src/utils/swarm/permissionSync.ts

  ## Overview

  When a worker agent needs permission for a tool use, it can forward the
  request to the team leader, who can approve or deny it.

  The system uses two paths:

  1. **File-based path** (legacy): Pending requests are written to
     `~/.claude/teams/<team>/permissions/pending/<id>.json`.  Resolved
     responses are placed in the `resolved/` subdirectory.

  2. **Mailbox path** (preferred): Messages are sent through
     `ClaudeCode.Utils.Swarm.TeammateMailbox`, which routes to the in-process
     agent (fast) or falls back to the filesystem mailbox.

  ## Request lifecycle

  ```
  Worker                       Leader
    │                             │
    ├─ write_permission_request ──►│
    │                             ├─ read_pending_permissions
    │                             ├─ (user approves/denies)
    │                             ├─ resolve_permission ──►
    │                             │
    ◄─ poll_for_response ─────────┤
    ├─ delete_resolved_permission─►
  ```
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.TeamHelpers

  # ── Types ──────────────────────────────────────────────────────────────────

  @type permission_request :: %{
          id: String.t(),
          worker_id: String.t(),
          worker_name: String.t(),
          worker_color: String.t() | nil,
          team_name: String.t(),
          tool_name: String.t(),
          tool_use_id: String.t(),
          description: String.t(),
          input: map(),
          permission_suggestions: list(),
          status: :pending | :approved | :rejected,
          resolved_by: :worker | :leader | nil,
          resolved_at: integer() | nil,
          feedback: String.t() | nil,
          updated_input: map() | nil,
          permission_updates: list() | nil,
          created_at: integer()
        }

  @type permission_resolution :: %{
          decision: :approved | :rejected,
          resolved_by: :worker | :leader,
          feedback: String.t() | nil,
          updated_input: map() | nil,
          permission_updates: list() | nil
        }

  @type permission_response :: %{
          request_id: String.t(),
          decision: :approved | :denied,
          timestamp: String.t(),
          feedback: String.t() | nil,
          updated_input: map() | nil,
          permission_updates: list() | nil
        }

  # ── Path helpers ────────────────────────────────────────────────────────────

  @doc "Return the base permissions directory for a team."
  @spec get_permission_dir(String.t()) :: String.t()
  def get_permission_dir(team_name) do
    Path.join(TeamHelpers.get_team_dir(team_name), "permissions")
  end

  defp pending_dir(team_name), do: Path.join(get_permission_dir(team_name), "pending")
  defp resolved_dir(team_name), do: Path.join(get_permission_dir(team_name), "resolved")

  defp pending_request_path(team_name, request_id),
    do: Path.join(pending_dir(team_name), "#{request_id}.json")

  defp resolved_request_path(team_name, request_id),
    do: Path.join(resolved_dir(team_name), "#{request_id}.json")

  defp ensure_permission_dirs(team_name) do
    for dir <- [get_permission_dir(team_name), pending_dir(team_name), resolved_dir(team_name)] do
      File.mkdir_p!(dir)
    end

    :ok
  end

  # ── Request ID generation ────────────────────────────────────────────────────

  @doc "Generate a unique permission request ID."
  @spec generate_request_id() :: String.t()
  def generate_request_id do
    rand = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "perm-#{System.system_time(:millisecond)}-#{rand}"
  end

  @doc "Generate a unique sandbox permission request ID."
  @spec generate_sandbox_request_id() :: String.t()
  def generate_sandbox_request_id do
    rand = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "sandbox-#{System.system_time(:millisecond)}-#{rand}"
  end

  # ── Request creation ─────────────────────────────────────────────────────────

  @doc "Create a new permission request struct."
  @spec create_permission_request(%{
          required(:tool_name) => String.t(),
          required(:tool_use_id) => String.t(),
          required(:input) => map(),
          required(:description) => String.t(),
          optional(:permission_suggestions) => list(),
          optional(:team_name) => String.t() | nil,
          optional(:worker_id) => String.t() | nil,
          optional(:worker_name) => String.t() | nil,
          optional(:worker_color) => String.t() | nil
        }) :: permission_request()
  def create_permission_request(params) do
    team_name =
      Map.get(params, :team_name) || System.get_env("CLAUDE_CODE_TEAM_NAME") ||
        raise "Team name is required for permission requests"

    worker_id =
      Map.get(params, :worker_id) || System.get_env("CLAUDE_CODE_AGENT_ID") ||
        raise "Worker ID is required for permission requests"

    worker_name =
      Map.get(params, :worker_name) || System.get_env("CLAUDE_CODE_AGENT_NAME") ||
        raise "Worker name is required for permission requests"

    worker_color = Map.get(params, :worker_color) || System.get_env("CLAUDE_CODE_AGENT_COLOR")

    %{
      id: generate_request_id(),
      worker_id: worker_id,
      worker_name: worker_name,
      worker_color: worker_color,
      team_name: team_name,
      tool_name: params.tool_name,
      tool_use_id: params.tool_use_id,
      description: params.description,
      input: params.input,
      permission_suggestions: Map.get(params, :permission_suggestions, []),
      status: :pending,
      resolved_by: nil,
      resolved_at: nil,
      feedback: nil,
      updated_input: nil,
      permission_updates: nil,
      created_at: System.system_time(:millisecond)
    }
  end

  # ── File-based permission request I/O ────────────────────────────────────────

  @doc """
  Write a permission request to the pending directory.

  Returns `{:ok, request}` on success.
  """
  @spec write_permission_request(permission_request()) ::
          {:ok, permission_request()} | {:error, term()}
  def write_permission_request(request) do
    ensure_permission_dirs(request.team_name)
    pending_path = pending_request_path(request.team_name, request.id)

    case Jason.encode(request_to_json_map(request)) do
      {:ok, json} ->
        case File.write(pending_path, json) do
          :ok ->
            Logger.debug(
              "[PermissionSync] Wrote pending request #{request.id} from #{request.worker_name} for #{request.tool_name}"
            )

            {:ok, request}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Alias for `write_permission_request/1` for backward compatibility."
  @spec submit_permission_request(permission_request()) ::
          {:ok, permission_request()} | {:error, term()}
  def submit_permission_request(request), do: write_permission_request(request)

  @doc """
  Read all pending permission requests for a team, sorted oldest-first.
  """
  @spec read_pending_permissions(String.t() | nil) :: [permission_request()]
  def read_pending_permissions(team_name \\ nil) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      Logger.debug("[PermissionSync] No team name available")
      []
    else
      dir = pending_dir(team)

      case File.ls(dir) do
        {:error, :enoent} ->
          []

        {:error, reason} ->
          Logger.debug("[PermissionSync] Failed to read pending requests: #{reason}")
          []

        {:ok, files} ->
          files
          |> Enum.filter(&(String.ends_with?(&1, ".json") && &1 != ".lock"))
          |> Enum.flat_map(fn file ->
            path = Path.join(dir, file)

            case read_request_file(path) do
              {:ok, req} -> [req]
              {:error, reason} ->
                Logger.debug("[PermissionSync] Failed to read #{file}: #{reason}")
                []
            end
          end)
          |> Enum.sort_by(& &1.created_at)
      end
    end
  end

  @doc """
  Read a resolved permission request by ID.

  Returns `{:ok, request}` if found, `{:ok, nil}` if not yet resolved.
  """
  @spec read_resolved_permission(String.t(), String.t() | nil) ::
          {:ok, permission_request() | nil} | {:error, term()}
  def read_resolved_permission(request_id, team_name \\ nil) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      {:ok, nil}
    else
      resolved_path = resolved_request_path(team, request_id)

      case read_request_file(resolved_path) do
        {:ok, req} -> {:ok, req}
        {:error, :enoent} -> {:ok, nil}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Resolve a permission request — move from pending/ to resolved/.

  Returns `{:ok, true}` on success, `{:ok, false}` if request not found.
  """
  @spec resolve_permission(String.t(), permission_resolution(), String.t() | nil) ::
          {:ok, boolean()} | {:error, term()}
  def resolve_permission(request_id, resolution, team_name \\ nil) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      Logger.debug("[PermissionSync] No team name available")
      {:ok, false}
    else
      ensure_permission_dirs(team)
      pending_path = pending_request_path(team, request_id)
      resolved_path = resolved_request_path(team, request_id)

      case read_request_file(pending_path) do
        {:error, :enoent} ->
          Logger.debug("[PermissionSync] Pending request not found: #{request_id}")
          {:ok, false}

        {:error, reason} ->
          {:error, reason}

        {:ok, request} ->
          resolved_request = %{
            request
            | status: if(resolution.decision == :approved, do: :approved, else: :rejected),
              resolved_by: resolution.resolved_by,
              resolved_at: System.system_time(:millisecond),
              feedback: resolution.feedback,
              updated_input: resolution.updated_input,
              permission_updates: resolution.permission_updates
          }

          with {:ok, json} <- Jason.encode(request_to_json_map(resolved_request)),
               :ok <- File.write(resolved_path, json),
               :ok <- File.rm(pending_path) do
            Logger.debug(
              "[PermissionSync] Resolved #{request_id} with #{resolution.decision}"
            )

            {:ok, true}
          end
      end
    end
  end

  @doc """
  Delete a resolved permission file.

  Called after a worker has processed the resolution.
  """
  @spec delete_resolved_permission(String.t(), String.t() | nil) :: {:ok, boolean()}
  def delete_resolved_permission(request_id, team_name \\ nil) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      {:ok, false}
    else
      resolved_path = resolved_request_path(team, request_id)

      case File.rm(resolved_path) do
        :ok ->
          Logger.debug("[PermissionSync] Deleted resolved permission: #{request_id}")
          {:ok, true}

        {:error, :enoent} ->
          {:ok, false}

        {:error, reason} ->
          Logger.debug("[PermissionSync] Failed to delete resolved permission: #{reason}")
          {:ok, false}
      end
    end
  end

  @doc """
  Poll for a permission response (worker-side convenience).

  Returns `{:ok, response}` if resolved, `{:ok, nil}` if still pending.
  """
  @spec poll_for_response(String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, permission_response() | nil} | {:error, term()}
  def poll_for_response(request_id, _agent_name \\ nil, team_name \\ nil) do
    case read_resolved_permission(request_id, team_name) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, resolved} ->
        timestamp =
          if resolved.resolved_at do
            DateTime.from_unix!(div(resolved.resolved_at, 1000)) |> DateTime.to_iso8601()
          else
            DateTime.from_unix!(div(resolved.created_at, 1000)) |> DateTime.to_iso8601()
          end

        response = %{
          request_id: resolved.id,
          decision: if(resolved.status == :approved, do: :approved, else: :denied),
          timestamp: timestamp,
          feedback: resolved.feedback,
          updated_input: resolved.updated_input,
          permission_updates: resolved.permission_updates
        }

        {:ok, response}

      {:error, _} = err ->
        err
    end
  end

  @doc "Alias for `delete_resolved_permission/2`."
  @spec remove_worker_response(String.t(), String.t() | nil, String.t() | nil) :: {:ok, boolean()}
  def remove_worker_response(request_id, _agent_name \\ nil, team_name \\ nil) do
    delete_resolved_permission(request_id, team_name)
  end

  @doc """
  Clean up resolved permission files older than `max_age_ms` milliseconds.

  Returns `{:ok, count}` with the number of files removed.
  """
  @spec cleanup_old_resolutions(String.t() | nil, non_neg_integer()) :: {:ok, non_neg_integer()}
  def cleanup_old_resolutions(team_name \\ nil, max_age_ms \\ 3_600_000) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      {:ok, 0}
    else
      dir = resolved_dir(team)
      now = System.system_time(:millisecond)

      case File.ls(dir) do
        {:error, :enoent} ->
          {:ok, 0}

        {:error, reason} ->
          Logger.debug("[PermissionSync] Failed to cleanup resolutions: #{reason}")
          {:ok, 0}

        {:ok, files} ->
          count =
            files
            |> Enum.filter(&String.ends_with?(&1, ".json"))
            |> Enum.reduce(0, fn file, acc ->
              path = Path.join(dir, file)

              removed =
                case read_request_file(path) do
                  {:ok, req} ->
                    resolved_at = req.resolved_at || req.created_at

                    if now - resolved_at >= max_age_ms do
                      File.rm(path)
                      true
                    else
                      false
                    end

                  {:error, _} ->
                    # Unparseable — clean it up anyway
                    File.rm(path)
                    true
                end

              if removed, do: acc + 1, else: acc
            end)

          if count > 0 do
            Logger.debug("[PermissionSync] Cleaned up #{count} old resolutions")
          end

          {:ok, count}
      end
    end
  end

  # ── Role helpers ────────────────────────────────────────────────────────────

  @doc "Check if the current agent is the team leader."
  @spec is_team_leader?(String.t() | nil) :: boolean()
  def is_team_leader?(team_name \\ nil) do
    _team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")
    agent_id = System.get_env("CLAUDE_CODE_AGENT_ID")
    is_nil(agent_id) || agent_id == "team-lead"
  end

  @doc "Check if the current agent is a swarm worker."
  @spec is_swarm_worker?() :: boolean()
  def is_swarm_worker? do
    team_name = System.get_env("CLAUDE_CODE_TEAM_NAME")
    agent_id = System.get_env("CLAUDE_CODE_AGENT_ID")
    !is_nil(team_name) && !is_nil(agent_id) && !is_team_leader?()
  end

  @doc "Get the leader's name from the team file."
  @spec get_leader_name(String.t() | nil) :: String.t() | nil
  def get_leader_name(team_name \\ nil) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      nil
    else
      case ClaudeCode.Utils.Swarm.TeamFile.read(team) do
        nil ->
          Logger.debug("[PermissionSync] Team file not found for team: #{team}")
          nil

        team_file ->
          lead_member = Enum.find(team_file.members, &(&1.agent_id == team_file.lead_agent_id))
          (lead_member && lead_member.name) || "team-lead"
      end
    end
  end

  # ── Mailbox-based permission system ─────────────────────────────────────────

  @doc """
  Send a permission request to the leader via mailbox.
  """
  @spec send_permission_request_via_mailbox(permission_request()) :: {:ok, boolean()}
  def send_permission_request_via_mailbox(request) do
    leader_name = get_leader_name(request.team_name)

    if is_nil(leader_name) do
      Logger.debug("[PermissionSync] Cannot send permission request: leader name not found")
      {:ok, false}
    else
      message = %{
        "type" => "permission_request",
        "request_id" => request.id,
        "agent_id" => request.worker_name,
        "tool_name" => request.tool_name,
        "tool_use_id" => request.tool_use_id,
        "description" => request.description,
        "input" => request.input,
        "permission_suggestions" => request.permission_suggestions
      }

      result =
        ClaudeCode.Utils.Swarm.TeammateMailbox.write_structured(
          leader_name,
          request.worker_name,
          message,
          request.team_name
        )

      case result do
        :ok ->
          Logger.debug(
            "[PermissionSync] Sent permission request #{request.id} to leader #{leader_name} via mailbox"
          )

          {:ok, true}

        {:error, reason} ->
          Logger.debug("[PermissionSync] Failed to send permission request: #{reason}")
          {:ok, false}
      end
    end
  end

  @doc """
  Send a permission response to a worker via mailbox.
  """
  @spec send_permission_response_via_mailbox(
          String.t(),
          permission_resolution(),
          String.t(),
          String.t() | nil
        ) :: {:ok, boolean()}
  def send_permission_response_via_mailbox(worker_name, resolution, request_id, team_name \\ nil) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      Logger.debug("[PermissionSync] Cannot send permission response: team name not found")
      {:ok, false}
    else
      sender_name = System.get_env("CLAUDE_CODE_AGENT_NAME") || "team-lead"

      message = %{
        "type" => "permission_response",
        "request_id" => request_id,
        "subtype" => if(resolution.decision == :approved, do: "success", else: "error"),
        "error" => resolution.feedback,
        "updated_input" => resolution.updated_input,
        "permission_updates" => resolution.permission_updates
      }

      result =
        ClaudeCode.Utils.Swarm.TeammateMailbox.write_structured(
          worker_name,
          sender_name,
          message,
          team
        )

      case result do
        :ok ->
          Logger.debug(
            "[PermissionSync] Sent permission response for #{request_id} to #{worker_name} via mailbox"
          )

          {:ok, true}

        {:error, reason} ->
          Logger.debug("[PermissionSync] Failed to send permission response: #{reason}")
          {:ok, false}
      end
    end
  end

  @doc """
  Send a sandbox permission request to the leader via mailbox.
  """
  @spec send_sandbox_permission_request_via_mailbox(String.t(), String.t(), String.t() | nil) ::
          {:ok, boolean()}
  def send_sandbox_permission_request_via_mailbox(host, request_id, team_name \\ nil) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      Logger.debug(
        "[PermissionSync] Cannot send sandbox permission request: team name not found"
      )

      {:ok, false}
    else
      leader_name = get_leader_name(team)

      if is_nil(leader_name) do
        Logger.debug(
          "[PermissionSync] Cannot send sandbox permission request: leader name not found"
        )

        {:ok, false}
      else
        worker_id = System.get_env("CLAUDE_CODE_AGENT_ID")
        worker_name = System.get_env("CLAUDE_CODE_AGENT_NAME")
        worker_color = System.get_env("CLAUDE_CODE_AGENT_COLOR")

        if is_nil(worker_id) || is_nil(worker_name) do
          Logger.debug(
            "[PermissionSync] Cannot send sandbox permission request: worker ID or name not found"
          )

          {:ok, false}
        else
          message = %{
            "type" => "sandbox_permission_request",
            "request_id" => request_id,
            "worker_id" => worker_id,
            "worker_name" => worker_name,
            "worker_color" => worker_color,
            "host" => host
          }

          result =
            ClaudeCode.Utils.Swarm.TeammateMailbox.write_structured(
              leader_name,
              worker_name,
              message,
              team
            )

          case result do
            :ok ->
              Logger.debug(
                "[PermissionSync] Sent sandbox permission request #{request_id} for host #{host}"
              )

              {:ok, true}

            {:error, reason} ->
              Logger.debug("[PermissionSync] Failed to send sandbox permission request: #{reason}")
              {:ok, false}
          end
        end
      end
    end
  end

  @doc """
  Send a sandbox permission response to a worker via mailbox.
  """
  @spec send_sandbox_permission_response_via_mailbox(
          String.t(),
          String.t(),
          String.t(),
          boolean(),
          String.t() | nil
        ) :: {:ok, boolean()}
  def send_sandbox_permission_response_via_mailbox(
        worker_name,
        request_id,
        host,
        allow,
        team_name \\ nil
      ) do
    team = team_name || System.get_env("CLAUDE_CODE_TEAM_NAME")

    if is_nil(team) do
      Logger.debug(
        "[PermissionSync] Cannot send sandbox permission response: team name not found"
      )

      {:ok, false}
    else
      sender_name = System.get_env("CLAUDE_CODE_AGENT_NAME") || "team-lead"

      message = %{
        "type" => "sandbox_permission_response",
        "request_id" => request_id,
        "host" => host,
        "allow" => allow
      }

      result =
        ClaudeCode.Utils.Swarm.TeammateMailbox.write_structured(
          worker_name,
          sender_name,
          message,
          team
        )

      case result do
        :ok ->
          Logger.debug(
            "[PermissionSync] Sent sandbox permission response for #{request_id} (host: #{host}, allow: #{allow})"
          )

          {:ok, true}

        {:error, reason} ->
          Logger.debug("[PermissionSync] Failed to send sandbox permission response: #{reason}")
          {:ok, false}
      end
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp read_request_file(path) do
    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, map} -> {:ok, request_from_json_map(map)}
          {:error, reason} -> {:error, "JSON parse error: #{inspect(reason)}"}
        end

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request_from_json_map(map) do
    %{
      id: Map.get(map, "id", ""),
      worker_id: Map.get(map, "workerId", ""),
      worker_name: Map.get(map, "workerName", ""),
      worker_color: Map.get(map, "workerColor"),
      team_name: Map.get(map, "teamName", ""),
      tool_name: Map.get(map, "toolName", ""),
      tool_use_id: Map.get(map, "toolUseId", ""),
      description: Map.get(map, "description", ""),
      input: Map.get(map, "input", %{}),
      permission_suggestions: Map.get(map, "permissionSuggestions", []),
      status: parse_status(Map.get(map, "status", "pending")),
      resolved_by: parse_resolved_by(Map.get(map, "resolvedBy")),
      resolved_at: Map.get(map, "resolvedAt"),
      feedback: Map.get(map, "feedback"),
      updated_input: Map.get(map, "updatedInput"),
      permission_updates: Map.get(map, "permissionUpdates"),
      created_at: Map.get(map, "createdAt", 0)
    }
  end

  defp request_to_json_map(req) do
    %{
      "id" => req.id,
      "workerId" => req.worker_id,
      "workerName" => req.worker_name,
      "workerColor" => req.worker_color,
      "teamName" => req.team_name,
      "toolName" => req.tool_name,
      "toolUseId" => req.tool_use_id,
      "description" => req.description,
      "input" => req.input,
      "permissionSuggestions" => req.permission_suggestions,
      "status" => Atom.to_string(req.status),
      "resolvedBy" => if(req.resolved_by, do: Atom.to_string(req.resolved_by)),
      "resolvedAt" => req.resolved_at,
      "feedback" => req.feedback,
      "updatedInput" => req.updated_input,
      "permissionUpdates" => req.permission_updates,
      "createdAt" => req.created_at
    }
  end

  defp parse_status("approved"), do: :approved
  defp parse_status("rejected"), do: :rejected
  defp parse_status(_), do: :pending

  defp parse_resolved_by("worker"), do: :worker
  defp parse_resolved_by("leader"), do: :leader
  defp parse_resolved_by(_), do: nil
end
