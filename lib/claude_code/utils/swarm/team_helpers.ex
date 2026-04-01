defmodule ClaudeCode.Utils.Swarm.TeamHelpers do
  @moduledoc """
  Team file helpers: path resolution, CRUD, member management, cleanup.

  Ported from: src/utils/swarm/teamHelpers.ts

  This module extends `ClaudeCode.Utils.Swarm.TeamFile` with higher-level
  operations — member removal, active-status toggling, mode changes, and
  full directory cleanup (including git worktrees).

  ## Notes

  - All write operations are synchronous and atomic (write-to-tmp → rename).
  - `set_member_active/3`, `set_member_mode/3`, and `set_multiple_member_modes/2`
    are no-ops when the requested value matches the current stored value, to
    avoid unnecessary I/O.
  - `cleanup_team_directories/1` removes the team config directory and the
    corresponding tasks directory, and attempts to prune git worktrees.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.TeamFile

  # ── Name sanitisation ──────────────────────────────────────────────────────

  @doc """
  Sanitise a name for use in tmux window names, worktree paths, and file paths.

  Replaces all non-alphanumeric characters with hyphens and lowercases.
  """
  @spec sanitize_name(String.t()) :: String.t()
  def sanitize_name(name) do
    name
    |> String.replace(~r/[^a-zA-Z0-9]/, "-")
    |> String.downcase()
  end

  @doc """
  Sanitise an agent name for use in deterministic agent IDs.

  Replaces `@` with `-` to prevent ambiguity in the `agentName@teamName` format.
  """
  @spec sanitize_agent_name(String.t()) :: String.t()
  def sanitize_agent_name(name) do
    String.replace(name, "@", "-")
  end

  # ── Path helpers ────────────────────────────────────────────────────────────

  @doc "Return the directory for a given team."
  @spec get_team_dir(String.t()) :: String.t()
  def get_team_dir(team_name) do
    TeamFile.dir(team_name)
  end

  @doc "Return the path to a team's config.json."
  @spec get_team_file_path(String.t()) :: String.t()
  def get_team_file_path(team_name) do
    TeamFile.path(team_name)
  end

  # ── Read / write ────────────────────────────────────────────────────────────

  @doc "Read a team file synchronously; returns nil on any error."
  @spec read_team_file(String.t()) :: TeamFile.t() | nil
  def read_team_file(team_name), do: TeamFile.read(team_name)

  @doc "Read a team file asynchronously (returns a Task)."
  @spec read_team_file_async(String.t()) :: Task.t()
  def read_team_file_async(team_name) do
    Task.async(fn -> TeamFile.read(team_name) end)
  end

  @doc "Write a team file atomically."
  @spec write_team_file(TeamFile.t()) :: :ok | {:error, term()}
  def write_team_file(%TeamFile{} = team_file), do: TeamFile.write(team_file)

  # ── Member management ───────────────────────────────────────────────────────

  @doc """
  Remove a teammate from the team file by agent ID or name.

  Returns `true` if the member was found and removed, `false` otherwise.
  """
  @spec remove_teammate_from_team_file(String.t(), %{
          optional(:agent_id) => String.t(),
          optional(:name) => String.t()
        }) :: boolean()
  def remove_teammate_from_team_file(team_name, identifier) do
    agent_id = Map.get(identifier, :agent_id)
    name = Map.get(identifier, :name)
    identifier_str = agent_id || name

    if is_nil(identifier_str) do
      Logger.debug("[TeamHelpers] remove_teammate_from_team_file called with no identifier")
      false
    else
      case read_team_file(team_name) do
        nil ->
          Logger.debug(
            "[TeamHelpers] Cannot remove #{identifier_str}: failed to read team file for #{team_name}"
          )

          false

        team_file ->
          original_length = length(team_file.members)

          updated_members =
            Enum.reject(team_file.members, fn m ->
              (agent_id && m.agent_id == agent_id) ||
                (name && m.name == name)
            end)

          if length(updated_members) == original_length do
            Logger.debug(
              "[TeamHelpers] Teammate #{identifier_str} not found in team file for #{team_name}"
            )

            false
          else
            write_team_file(%{team_file | members: updated_members})
            Logger.debug("[TeamHelpers] Removed teammate #{identifier_str} from #{team_name}")
            true
          end
      end
    end
  end

  @doc """
  Add a pane ID to the hidden panes list in the team file.

  Returns `true` if added, `false` if the team does not exist.
  """
  @spec add_hidden_pane_id(String.t(), String.t()) :: boolean()
  def add_hidden_pane_id(team_name, pane_id) do
    case read_team_file(team_name) do
      nil ->
        false

      team_file ->
        hidden = team_file.hidden_pane_ids || []

        if pane_id in hidden do
          true
        else
          updated = %{team_file | hidden_pane_ids: [pane_id | hidden]}
          write_team_file(updated)
          Logger.debug("[TeamHelpers] Added #{pane_id} to hidden panes for #{team_name}")
          true
        end
    end
  end

  @doc """
  Remove a pane ID from the hidden panes list.

  Returns `true` if removed, `false` if the team does not exist.
  """
  @spec remove_hidden_pane_id(String.t(), String.t()) :: boolean()
  def remove_hidden_pane_id(team_name, pane_id) do
    case read_team_file(team_name) do
      nil ->
        false

      team_file ->
        hidden = team_file.hidden_pane_ids || []

        if pane_id in hidden do
          updated = %{team_file | hidden_pane_ids: List.delete(hidden, pane_id)}
          write_team_file(updated)
          Logger.debug("[TeamHelpers] Removed #{pane_id} from hidden panes for #{team_name}")
        end

        true
    end
  end

  @doc """
  Remove a member from the team by their tmux pane ID.

  Also removes from `hidden_pane_ids` if present.
  Returns `true` if removed, `false` if team or member not found.
  """
  @spec remove_member_from_team(String.t(), String.t()) :: boolean()
  def remove_member_from_team(team_name, tmux_pane_id) do
    case read_team_file(team_name) do
      nil ->
        false

      team_file ->
        if Enum.any?(team_file.members, &(&1.tmux_pane_id == tmux_pane_id)) do
          updated_members = Enum.reject(team_file.members, &(&1.tmux_pane_id == tmux_pane_id))
          hidden = (team_file.hidden_pane_ids || []) |> List.delete(tmux_pane_id)
          updated = %{team_file | members: updated_members, hidden_pane_ids: hidden}
          write_team_file(updated)
          Logger.debug("[TeamHelpers] Removed member with pane #{tmux_pane_id} from #{team_name}")
          true
        else
          false
        end
    end
  end

  @doc """
  Remove a member from the team by their agent ID.

  Preferred over `remove_member_from_team/2` for in-process teammates that
  all share the same (empty) tmux pane ID.
  """
  @spec remove_member_by_agent_id(String.t(), String.t()) :: boolean()
  def remove_member_by_agent_id(team_name, agent_id) do
    case read_team_file(team_name) do
      nil ->
        false

      team_file ->
        if Enum.any?(team_file.members, &(&1.agent_id == agent_id)) do
          updated_members = Enum.reject(team_file.members, &(&1.agent_id == agent_id))
          write_team_file(%{team_file | members: updated_members})
          Logger.debug("[TeamHelpers] Removed member #{agent_id} from #{team_name}")
          true
        else
          false
        end
    end
  end

  @doc """
  Set a team member's permission mode.

  No-op if the mode hasn't changed. Returns `true` on success, `false` otherwise.
  """
  @spec set_member_mode(String.t(), String.t(), atom()) :: boolean()
  def set_member_mode(team_name, member_name, mode) do
    case read_team_file(team_name) do
      nil ->
        false

      team_file ->
        case Enum.find(team_file.members, &(&1.name == member_name)) do
          nil ->
            Logger.debug(
              "[TeamHelpers] Cannot set mode: member #{member_name} not found in #{team_name}"
            )

            false

          member ->
            if Map.get(member, :mode) == mode do
              true
            else
              updated_members =
                Enum.map(team_file.members, fn m ->
                  if m.name == member_name, do: Map.put(m, :mode, mode), else: m
                end)

              write_team_file(%{team_file | members: updated_members})
              Logger.debug("[TeamHelpers] Set #{member_name} in #{team_name} to mode: #{mode}")
              true
            end
        end
    end
  end

  @doc """
  Sync the current teammate's mode to config.json so the team lead can see it.

  No-op if not running as a teammate (no `CLAUDE_CODE_TEAM_NAME` env var).
  """
  @spec sync_teammate_mode(atom(), String.t() | nil) :: :ok
  def sync_teammate_mode(mode, team_name_override \\ nil) do
    team_name = team_name_override || System.get_env("CLAUDE_CODE_TEAM_NAME")
    agent_name = System.get_env("CLAUDE_CODE_AGENT_NAME")

    if team_name && agent_name do
      set_member_mode(team_name, agent_name, mode)
    end

    :ok
  end

  @doc """
  Set multiple team members' permission modes in a single atomic write.

  Returns `true` if the team file was updated, `false` if not found.
  """
  @spec set_multiple_member_modes(String.t(), [%{member_name: String.t(), mode: atom()}]) ::
          boolean()
  def set_multiple_member_modes(team_name, mode_updates) do
    case read_team_file(team_name) do
      nil ->
        false

      team_file ->
        update_map =
          Map.new(mode_updates, fn %{member_name: name, mode: mode} -> {name, mode} end)

        {updated_members, any_changed?} =
          Enum.map_reduce(team_file.members, false, fn member, changed ->
            case Map.get(update_map, member.name) do
              nil ->
                {member, changed}

              new_mode ->
                if Map.get(member, :mode) == new_mode do
                  {member, changed}
                else
                  {Map.put(member, :mode, new_mode), true}
                end
            end
          end)

        if any_changed? do
          write_team_file(%{team_file | members: updated_members})
          Logger.debug("[TeamHelpers] Set #{length(mode_updates)} modes in #{team_name}")
        end

        true
    end
  end

  @doc """
  Set a team member's active status.

  Reads and writes asynchronously to avoid blocking the caller.
  """
  @spec set_member_active(String.t(), String.t(), boolean()) :: :ok
  def set_member_active(team_name, member_name, is_active) do
    case read_team_file(team_name) do
      nil ->
        Logger.debug("[TeamHelpers] Cannot set active: team #{team_name} not found")
        :ok

      team_file ->
        case Enum.find(team_file.members, &(&1.name == member_name)) do
          nil ->
            Logger.debug(
              "[TeamHelpers] Cannot set active: member #{member_name} not found in #{team_name}"
            )

            :ok

          member ->
            if Map.get(member, :is_active) == is_active do
              :ok
            else
              updated_members =
                Enum.map(team_file.members, fn m ->
                  if m.name == member_name, do: Map.put(m, :is_active, is_active), else: m
                end)

              write_team_file(%{team_file | members: updated_members})
              status = if is_active, do: "active", else: "idle"

              Logger.debug(
                "[TeamHelpers] Set #{member_name} in #{team_name} to #{status}"
              )

              :ok
            end
        end
    end
  end

  # ── Worktree helpers ────────────────────────────────────────────────────────

  @doc """
  Attempt to remove a git worktree at `worktree_path`.

  First tries `git worktree remove --force`, then falls back to `File.rm_rf`.
  Safe to call on non-existent paths.
  """
  @spec destroy_worktree(String.t()) :: :ok
  def destroy_worktree(worktree_path) do
    git_file_path = Path.join(worktree_path, ".git")

    main_repo_path =
      case File.read(git_file_path) do
        {:ok, content} ->
          case Regex.run(~r/^gitdir:\s*(.+)$/m, String.trim(content), capture: :all_but_first) do
            [worktree_git_dir] ->
              # Go up 2 levels from .git/worktrees/name to get to .git, then get parent
              worktree_git_dir
              |> Path.join("../..")
              |> Path.expand()
              |> Path.join("..")
              |> Path.expand()

            _ ->
              nil
          end

        _ ->
          nil
      end

    removed =
      if main_repo_path do
        case System.cmd("git", ["worktree", "remove", "--force", worktree_path],
               cd: main_repo_path,
               stderr_to_stdout: true
             ) do
          {_, 0} ->
            Logger.debug("[TeamHelpers] Removed worktree via git: #{worktree_path}")
            true

          {output, _} ->
            if String.contains?(output, "not a working tree") do
              Logger.debug("[TeamHelpers] Worktree already removed: #{worktree_path}")
              true
            else
              Logger.debug("[TeamHelpers] git worktree remove failed, falling back: #{output}")
              false
            end
        end
      else
        false
      end

    unless removed do
      case File.rm_rf(worktree_path) do
        {:ok, _} ->
          Logger.debug("[TeamHelpers] Removed worktree directory manually: #{worktree_path}")

        {:error, reason, path} ->
          Logger.debug("[TeamHelpers] Failed to remove worktree #{path}: #{reason}")
      end
    end

    :ok
  end

  # ── Team directory cleanup ──────────────────────────────────────────────────

  @doc """
  Remove team config directory, tasks directory, and any git worktrees.

  Called during swarm shutdown or after explicit team deletion.
  """
  @spec cleanup_team_directories(String.t()) :: :ok
  def cleanup_team_directories(team_name) do
    sanitized = sanitize_name(team_name)

    # Collect worktree paths BEFORE deleting the directory
    worktree_paths =
      case read_team_file(team_name) do
        nil ->
          []

        team_file ->
          team_file.members
          |> Enum.flat_map(fn m ->
            case Map.get(m, :worktree_path) do
              nil -> []
              path -> [path]
            end
          end)
      end

    # Clean up worktrees first
    Enum.each(worktree_paths, &destroy_worktree/1)

    # Clean up team directory
    team_dir = get_team_dir(team_name)

    case File.rm_rf(team_dir) do
      {:ok, _} ->
        Logger.debug("[TeamHelpers] Cleaned up team directory: #{team_dir}")

      {:error, reason, path} ->
        Logger.debug("[TeamHelpers] Failed to clean team directory #{path}: #{reason}")
    end

    # Clean up tasks directory
    tasks_dir = tasks_dir(sanitized)

    case File.rm_rf(tasks_dir) do
      {:ok, _} ->
        Logger.debug("[TeamHelpers] Cleaned up tasks directory: #{tasks_dir}")

      {:error, reason, path} ->
        Logger.debug("[TeamHelpers] Failed to clean tasks directory #{path}: #{reason}")
    end

    :ok
  end

  # ── Session cleanup tracking ────────────────────────────────────────────────

  @doc """
  Register a team for cleanup at session exit.
  Delegates to `ClaudeCode.Utils.Swarm.SessionCleanup.register/1`.
  """
  @spec register_team_for_session_cleanup(String.t()) :: :ok
  def register_team_for_session_cleanup(team_name) do
    ClaudeCode.Utils.Swarm.SessionCleanup.register(team_name)
  end

  @doc """
  Unregister a team from session cleanup tracking.
  Called after explicit deletion to prevent double-cleanup.
  """
  @spec unregister_team_for_session_cleanup(String.t()) :: :ok
  def unregister_team_for_session_cleanup(team_name) do
    ClaudeCode.Utils.Swarm.SessionCleanup.unregister(team_name)
  end

  @doc """
  Clean up all teams created during this session.
  Called by graceful shutdown hooks.
  """
  @spec cleanup_session_teams() :: :ok
  def cleanup_session_teams do
    ClaudeCode.Utils.Swarm.SessionCleanup.cleanup_all()
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp tasks_dir(sanitized_name) do
    home = System.get_env("HOME", "/tmp")
    Path.join([home, ".claude", "tasks", sanitized_name])
  end
end
