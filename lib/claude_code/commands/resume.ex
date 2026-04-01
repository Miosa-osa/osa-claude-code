defmodule ClaudeCode.Commands.Resume do
  @moduledoc """
  Resume command — resumes a previous conversation.

  Ported from:
    src/commands/resume/index.ts  (metadata)
    src/commands/resume/resume.tsx (implementation)

  ## Behaviour

  Without arguments (`/resume`):
  - Returns `{:show_picker, logs}` where `logs` is the list of resumable
    sessions for the current repository (including worktree paths). The host
    TUI layer is responsible for rendering the selector.

  With a UUID argument (`/resume <session-id>`):
  - Directly resumes the session if found. Returns `{:resume, session_id, log}`.
  - Falls back to a direct file lookup for sessions excluded from the
    enriched log list (e.g. first message > 16 KB).

  With a title search string (`/resume my feature branch`):
  - Searches sessions by custom title (exact match first).
  - If exactly one match is found, resumes it.
  - If multiple matches are found, returns `{:error, "Found N sessions…"}` and
    prompts the user to use `/resume` without args to pick.
  - If no match is found, returns `{:error, "Session … was not found."}`.

  ## Cross-project sessions

  When the selected session belongs to a different directory (not the current
  project or any of its git worktrees) the command returns
  `{:cross_project, command_to_run}` instead of resuming directly. The host
  layer is expected to copy the command to the clipboard and display it.

  ## Filtering

  Side-chain sessions (tool-use sub-agents) and the currently active session
  are excluded from the picker.
  """

  @behaviour ClaudeCode.Commands.Command

  alias ClaudeCode.Utils.SessionStorage

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/resume"

  @impl true
  def description, do: "Resume a previous conversation"

  @impl true
  def aliases, do: ["continue"]

  @impl true
  def execute(args, context) do
    current_session_id = Map.get(context, :session_id)
    original_cwd = Map.get(context, :original_cwd, File.cwd!())
    worktree_paths = get_worktree_paths(original_cwd)

    arg = case args && String.trim(args) do
      "" -> nil
      nil -> nil
      a -> a
    end

    if is_nil(arg) do
      # No argument — load all resumable sessions and return a picker signal.
      load_resumable_sessions(original_cwd, worktree_paths, current_session_id)
    else
      resolve_and_resume(arg, original_cwd, worktree_paths, current_session_id, context)
    end
  end

  # ── Public helpers ────────────────────────────────────────────────────────

  @doc """
  Filters a list of log entries to only those that can be resumed:
  - Excludes sidechain sessions.
  - Excludes the currently active session.
  """
  def filter_resumable_sessions(logs, current_session_id) do
    Enum.filter(logs, fn log ->
      !Map.get(log, :is_sidechain, false) &&
        Map.get(log, :session_id) != current_session_id
    end)
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp load_resumable_sessions(cwd, worktree_paths, current_session_id) do
    all_paths = [cwd | worktree_paths] |> Enum.uniq()

    case SessionStorage.load_same_repo_message_logs(all_paths) do
      {:ok, logs} ->
        resumable = filter_resumable_sessions(logs, current_session_id)

        if resumable == [] do
          {:error, "No conversations found to resume"}
        else
          {:show_picker, resumable}
        end

      {:error, _} ->
        {:error, "Failed to load conversations"}
    end
  end

  defp resolve_and_resume(arg, cwd, worktree_paths, current_session_id, context) do
    all_paths = [cwd | worktree_paths] |> Enum.uniq()

    case SessionStorage.load_same_repo_message_logs(all_paths) do
      {:error, _} ->
        {:error, "Failed to load conversations"}

      {:ok, []} ->
        {:error, "No conversations found to resume."}

      {:ok, logs} ->
        # 1. Try exact UUID match.
        maybe_uuid = validate_uuid(arg)

        if maybe_uuid do
          try_resume_by_uuid(maybe_uuid, logs, cwd, worktree_paths, context)
        else
          try_resume_by_title(arg, cwd, worktree_paths, current_session_id, context, logs)
        end
    end
  end

  defp try_resume_by_uuid(session_id, logs, cwd, worktree_paths, context) do
    matching =
      logs
      |> Enum.filter(fn l -> Map.get(l, :session_id) == session_id end)
      |> Enum.sort_by(fn l -> Map.get(l, :modified, ~U[1970-01-01 00:00:00Z]) end, {:desc, DateTime})

    log =
      case matching do
        [log | _] -> load_full_if_lite(log)
        [] ->
          # Direct file lookup fallback for sessions not in enriched logs.
          case SessionStorage.get_last_session_log(session_id) do
            {:ok, log} -> log
            _ -> nil
          end
      end

    if log do
      perform_resume(session_id, log, :slash_command_session_id, cwd, worktree_paths, context)
    else
      {:error, "Session #{session_id} was not found."}
    end
  end

  defp try_resume_by_title(arg, cwd, worktree_paths, _current_session_id, context, _logs) do
    case SessionStorage.search_sessions_by_custom_title(arg, cwd, exact: true) do
      [log] ->
        session_id = Map.get(log, :session_id)
        full_log = load_full_if_lite(log)
        perform_resume(session_id, full_log, :slash_command_title, cwd, worktree_paths, context)

      [_ | _] = many ->
        {:error,
         "Found #{length(many)} sessions matching #{inspect(arg)}. " <>
           "Please use /resume to pick a specific session."}

      [] ->
        {:error, "Session #{inspect(arg)} was not found."}
    end
  end

  defp perform_resume(session_id, log, entrypoint, cwd, worktree_paths, context) do
    # Check whether this session belongs to a different project.
    case check_cross_project(log, cwd, worktree_paths) do
      {:same_project, _} ->
        signal_resume(session_id, log, entrypoint, context)

      {:same_repo_worktree, _} ->
        # Same repo — worktree sessions can be resumed directly.
        signal_resume(session_id, log, entrypoint, context)

      {:cross_project, command} ->
        {:cross_project, command}
    end
  end

  defp signal_resume(session_id, log, entrypoint, context) do
    case Map.get(context, :resume) do
      nil ->
        {:resume, session_id, log, entrypoint}

      resume_fn when is_function(resume_fn) ->
        case resume_fn.(session_id, log, entrypoint) do
          :ok -> {:ok, :resumed}
          {:error, reason} -> {:error, "Failed to resume: #{reason}"}
        end
    end
  end

  defp check_cross_project(log, cwd, worktree_paths) do
    log_cwd = Map.get(log, :working_directory, cwd)
    all_known_paths = [cwd | worktree_paths] |> Enum.uniq()

    cond do
      log_cwd in all_known_paths -> {:same_project, log_cwd}
      same_repo?(log_cwd, cwd) -> {:same_repo_worktree, log_cwd}
      true ->
        command = "claude -r #{Map.get(log, :session_id)} --cwd #{log_cwd}"
        {:cross_project, command}
    end
  end

  defp same_repo?(path_a, path_b) do
    root_a = git_root(path_a)
    root_b = git_root(path_b)
    root_a != nil && root_b != nil && root_a == root_b
  end

  defp git_root(path) do
    case System.cmd("git", ["-C", path, "rev-parse", "--show-toplevel"],
           stderr_to_stdout: true
         ) do
      {output, 0} -> String.trim(output)
      _ -> nil
    end
  end

  defp get_worktree_paths(cwd) do
    case System.cmd("git", ["-C", cwd, "worktree", "list", "--porcelain"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        output
        |> String.split("\n")
        |> Enum.flat_map(fn line ->
          case String.split(line, " ", parts: 2) do
            ["worktree", path] -> [String.trim(path)]
            _ -> []
          end
        end)
        |> Enum.reject(fn p -> p == cwd end)

      _ ->
        []
    end
  end

  defp load_full_if_lite(log) do
    if Map.get(log, :is_lite, false) do
      case SessionStorage.load_full_log(Map.get(log, :session_id)) do
        {:ok, full} -> full
        _ -> log
      end
    else
      log
    end
  end

  defp validate_uuid(str) do
    uuid_pattern = ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

    if Regex.match?(uuid_pattern, str) do
      String.downcase(str)
    else
      nil
    end
  end
end
