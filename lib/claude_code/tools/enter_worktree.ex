defmodule ClaudeCode.Tools.EnterWorktree do
  @moduledoc """
  Create an isolated git worktree and switch the session into it.

  Ported from: src/tools/EnterWorktreeTool/EnterWorktreeTool.ts

  Creates a new git worktree under a sibling directory of the current git root,
  checks out a fresh branch, and updates the session's working directory so
  that subsequent tool calls operate inside the worktree.

  The worktree path and branch are tracked in the session state
  (`tool_permission_context.worktree_session`) so that `ExitWorktree` knows
  what to clean up.

  ## Branch naming

  The branch is automatically derived from `name` (when provided) or from a
  random slug.  The path is `<git_root>/../<session_id>-<slug>`.

  ## Worktree state in session context

  After a successful call the context carries:

      context.worktree_session = %{
        worktree_path:      "/path/to/worktree",
        worktree_branch:    "session-abc123-my-feature",
        original_cwd:       "/path/to/main/repo",
        original_head:      "<sha>"
      }
  """

  use ClaudeCode.Tool

  require Logger

  @impl ClaudeCode.Tool
  def name, do: "EnterWorktree"

  @impl ClaudeCode.Tool
  def description do
    """
    Create an isolated git worktree for the current session and switch into it.

    All subsequent file operations will be isolated to the new worktree.
    Use ExitWorktree to leave the worktree and optionally clean it up.

    Optionally provide a name for the worktree branch.  The name may only
    contain letters, digits, dots, underscores, dashes, and forward slashes
    (max 64 characters per segment).
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "name" => %{
          "type" => "string",
          "description" =>
            "Optional name for the worktree branch. " <>
              "Each segment may contain only letters, digits, dots, underscores, " <>
              "and dashes (max 64 chars total). A random name is generated if omitted.",
          "maxLength" => 64
        }
      }
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    case Map.get(params, "name") do
      nil ->
        :ok

      name ->
        cond do
          String.length(name) > 64 ->
            {:error, "Worktree name must be 64 characters or fewer", 1}

          not Regex.match?(~r/\A[a-zA-Z0-9._\-\/]+\z/, name) ->
            {:error,
             "Worktree name may only contain letters, digits, dots, underscores, dashes, and slashes",
             1}

          true ->
            :ok
        end
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, context) do
    # Block if we are already inside a worktree for this session.
    if get_in(context, [:worktree_session]) do
      {:ask, "Already in a worktree session. Create another one?"}
    else
      :allow
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    cwd = Map.get(context, :working_directory, File.cwd!())
    name = Map.get(params, "name")

    with {:ok, git_root} <- find_git_root(cwd),
         {:ok, session_info} <- create_worktree(git_root, name) do
      result_text =
        "Created worktree at #{session_info.worktree_path}" <>
          branch_info(session_info) <>
          ". The session is now working in the worktree. Use ExitWorktree to leave."

      modifier = fn ctx ->
        ctx
        |> Map.put(:working_directory, session_info.worktree_path)
        |> Map.put(:worktree_session, session_info)
      end

      {:ok, ClaudeCode.Tool.ok_result(result_text, context_modifier: modifier)}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "create an isolated git worktree and switch into it"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"name" => name}) when is_binary(name), do: name
  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  defp find_git_root(cwd) do
    case System.cmd("git", ["-C", cwd, "rev-parse", "--show-toplevel"],
           stderr_to_stdout: false
         ) do
      {root, 0} -> {:ok, String.trim(root)}
      _ -> {:error, "Not inside a git repository: #{cwd}"}
    end
  end

  defp create_worktree(git_root, name) do
    slug = name || random_slug()
    session_id = random_hex(6)
    branch_name = "session-#{session_id}-#{slug}"

    worktree_path = Path.join([Path.dirname(git_root), "#{Path.basename(git_root)}-#{branch_name}"])

    # Read HEAD commit for later change accounting.
    {head_sha, 0} = System.cmd("git", ["-C", git_root, "rev-parse", "HEAD"])
    head_sha = String.trim(head_sha)

    case System.cmd(
           "git",
           ["-C", git_root, "worktree", "add", "-b", branch_name, worktree_path],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        {:ok,
         %{
           worktree_path: worktree_path,
           worktree_branch: branch_name,
           original_cwd: git_root,
           original_head: head_sha
         }}

      {output, code} ->
        {:error, "git worktree add failed (exit #{code}): #{String.trim(output)}"}
    end
  end

  defp branch_info(%{worktree_branch: branch}) when is_binary(branch),
    do: " on branch #{branch}"

  defp branch_info(_), do: ""

  defp random_slug do
    adjectives = ~w[swift bright calm quiet bold sharp clean]
    nouns = ~w[fox owl wave rock star leaf]
    Enum.random(adjectives) <> "-" <> Enum.random(nouns)
  end

  defp random_hex(bytes) do
    :crypto.strong_rand_bytes(bytes) |> Base.encode16(case: :lower)
  end
end
