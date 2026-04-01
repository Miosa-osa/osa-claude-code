defmodule ClaudeCode.Tools.ExitWorktree do
  @moduledoc """
  Exit the current worktree session and return to the original directory.

  Ported from: src/tools/ExitWorktreeTool/ExitWorktreeTool.ts

  This tool is the inverse of `EnterWorktree`.  It:

  1. Guards that there is an active `worktree_session` in the context.
  2. For `action: "remove"` without `discard_changes: true`, counts uncommitted
     files and unmerged commits and refuses if any are found.
  3. Restores the session's working directory to `original_cwd`.
  4. Either leaves the worktree on disk (`action: "keep"`) or removes it via
     `git worktree remove --force` (`action: "remove"`).

  ## Safety

  Removal of a worktree that has uncommitted work requires the caller to
  explicitly pass `discard_changes: true`.  This matches the TypeScript source's
  fail-closed approach: `countWorktreeChanges` returns nil on git errors and is
  treated as "unsafe" — the tool refuses to remove.
  """

  use ClaudeCode.Tool

  require Logger

  @impl ClaudeCode.Tool
  def name, do: "ExitWorktree"

  @impl ClaudeCode.Tool
  def description do
    """
    Exit a worktree session created by EnterWorktree and restore the original working directory.

    Use action "keep" to leave the worktree and branch on disk for later use.
    Use action "remove" to delete the worktree and branch.  The tool will refuse
    to remove if there are uncommitted files or unmerged commits unless you also
    pass discard_changes: true.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => ["keep", "remove"],
          "description" =>
            "\"keep\" leaves the worktree and branch on disk; \"remove\" deletes both."
        },
        "discard_changes" => %{
          "type" => "boolean",
          "description" =>
            "Required true when action is \"remove\" and the worktree has uncommitted " <>
              "files or unmerged commits. The tool will refuse and list them otherwise."
        }
      },
      "required" => ["action"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(params, context) do
    session = Map.get(context, :worktree_session)

    if is_nil(session) do
      {:error,
       "No-op: there is no active EnterWorktree session to exit. " <>
         "This tool only operates on worktrees created by EnterWorktree in the current session.",
       1}
    else
      action = Map.get(params, "action")
      discard_changes = Map.get(params, "discard_changes", false)

      if action == "remove" and not discard_changes do
        check_worktree_clean(session)
      else
        :ok
      end
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    session = Map.get(context, :worktree_session, %{})
    action = Map.get(params, "action")

    worktree_path = Map.get(session, :worktree_path, "")
    original_cwd = Map.get(session, :original_cwd, File.cwd!())
    branch = Map.get(session, :worktree_branch)

    result =
      case action do
        "keep" ->
          keep_worktree(worktree_path, original_cwd, branch)

        "remove" ->
          remove_worktree(worktree_path, original_cwd, branch)

        _ ->
          {:error, "Unknown action: #{action}"}
      end

    case result do
      {:ok, message} ->
        modifier = fn ctx ->
          ctx
          |> Map.put(:working_directory, original_cwd)
          |> Map.delete(:worktree_session)
        end

        {:ok, ClaudeCode.Tool.ok_result(message, context_modifier: modifier)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl ClaudeCode.Tool
  def destructive?(params), do: Map.get(params, "action") == "remove"

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "exit a worktree session and return to the original directory"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"action" => action}), do: action
  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  # Returns :ok if clean, or {:error, message} if there is uncommitted work.
  defp check_worktree_clean(session) do
    path = Map.get(session, :worktree_path)
    original_head = Map.get(session, :original_head)

    case count_worktree_changes(path, original_head) do
      nil ->
        {:error,
         "Could not verify worktree state at #{path}. " <>
           "Refusing to remove without explicit confirmation. " <>
           "Re-invoke with discard_changes: true to proceed, or use action: \"keep\".",
         3}

      {0, 0} ->
        :ok

      {files, commits} ->
        parts =
          []
          |> maybe_add_part(files > 0, "#{files} uncommitted #{pluralise("file", files)}")
          |> maybe_add_part(
            commits > 0,
            "#{commits} #{pluralise("commit", commits)} on branch"
          )

        {:error,
         "Worktree has #{Enum.join(parts, " and ")}. " <>
           "Removing will discard this work permanently. " <>
           "Re-invoke with discard_changes: true, or use action: \"keep\".",
         2}
    end
  end

  defp count_worktree_changes(path, original_head) do
    status_result = System.cmd("git", ["-C", path, "status", "--porcelain"], stderr_to_stdout: false)

    case status_result do
      {output, 0} ->
        changed_files =
          output
          |> String.split("\n", trim: true)
          |> length()

        commits =
          if original_head do
            case System.cmd(
                   "git",
                   ["-C", path, "rev-list", "--count", "#{original_head}..HEAD"],
                   stderr_to_stdout: false
                 ) do
              {count_str, 0} ->
                String.trim(count_str) |> Integer.parse() |> elem(0)

              _ ->
                nil
            end
          else
            nil
          end

        if is_nil(commits) do
          # Cannot count commits without baseline — fail closed.
          nil
        else
          {changed_files, commits}
        end

      _ ->
        nil
    end
  end

  defp keep_worktree(worktree_path, original_cwd, branch) do
    branch_note = if branch, do: " on branch #{branch}", else: ""

    msg =
      "Exited worktree. Your work is preserved at #{worktree_path}#{branch_note}. " <>
        "Session is now back in #{original_cwd}."

    {:ok, msg}
  end

  defp remove_worktree(worktree_path, original_cwd, branch) do
    case System.cmd(
           "git",
           ["worktree", "remove", "--force", worktree_path],
           cd: original_cwd,
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        # Also delete the branch.
        if branch do
          System.cmd("git", ["branch", "-D", branch], cd: original_cwd, stderr_to_stdout: true)
        end

        msg =
          "Exited and removed worktree at #{worktree_path}. " <>
            "Session is now back in #{original_cwd}."

        {:ok, msg}

      {output, code} ->
        {:error, "git worktree remove failed (exit #{code}): #{String.trim(output)}"}
    end
  end

  defp maybe_add_part(list, false, _), do: list
  defp maybe_add_part(list, true, part), do: list ++ [part]

  defp pluralise(word, 1), do: word
  defp pluralise(word, _), do: word <> "s"
end
