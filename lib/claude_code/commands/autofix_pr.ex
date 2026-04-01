defmodule ClaudeCode.Commands.AutofixPr do
  @moduledoc """
  Auto-fix PR issues command.

  Ported from: src/commands/autofix-pr/index.js

  The TypeScript source is a stub (`isEnabled: () => false, isHidden: true`),
  meaning the feature was disabled / moved to a plugin at the time of the
  source snapshot. This Elixir port preserves the intent: given a PR number
  (or the current branch's open PR), fetch all review comments and attempt to
  apply automated fixes.

  ## Behaviour

  When executed:
  1. Resolves the PR number — either from `args` or from `gh pr view`.
  2. Fetches all PR review comments (code-level comments + PR-level comments)
     via the `gh` CLI.
  3. Builds a prompt instructing the model to read each comment, locate the
     relevant code, and apply the suggested fix.
  4. The model is allowed read/write access to the repository files plus a
     restricted set of git tools to create a follow-up commit.

  Because the upstream command was a stub, the full prompt logic is
  implemented here based on what the feature was designed to do.
  """

  @behaviour ClaudeCode.Commands.Command

  @allowed_tools [
    "Bash(gh pr view:*)",
    "Bash(gh api:*)",
    "Bash(git diff:*)",
    "Bash(git status:*)",
    "Bash(git add:*)",
    "Bash(git commit:*)",
    "Read",
    "Write",
    "Edit",
    "Glob",
    "Grep"
  ]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/autofix-pr"

  @impl true
  def description, do: "Auto-fix issues from PR review comments"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, _context) do
    pr_ref =
      case args && String.trim(args) do
        "" -> nil
        nil -> nil
        ref -> ref
      end

    prompt = build_prompt(pr_ref)

    {:prompt,
     %{
       content: [%{type: "text", text: prompt}],
       allowed_tools: @allowed_tools,
       progress_message: "auto-fixing PR review comments"
     }}
  end

  # ── Public helpers ────────────────────────────────────────────────────────

  def allowed_tools, do: @allowed_tools

  # ── Private ───────────────────────────────────────────────────────────────

  defp build_prompt(pr_ref) do
    pr_resolution =
      if pr_ref do
        "The target PR is: #{pr_ref}"
      else
        "Use `gh pr view --json number,headRepository` to find the current branch's open PR."
      end

    """
    You are an AI assistant helping to address PR review comments automatically.

    #{pr_resolution}

    ## Steps

    1. Fetch the PR number and repository info:
       ```
       gh pr view --json number,headRepository,headRefName
       ```

    2. Fetch all review comments (code-level):
       ```
       gh api /repos/{owner}/{repo}/pulls/{number}/comments
       ```

    3. Fetch all PR-level comments:
       ```
       gh api /repos/{owner}/{repo}/issues/{number}/comments
       ```

    4. For each actionable review comment:
       a. Read the file at the path referenced by the comment.
       b. Understand what the reviewer is requesting.
       c. Apply the fix using the Write or Edit tool.
       d. If the comment references a diff hunk, use the `diff_hunk` field to
          locate the exact line(s) being discussed.

    5. After addressing all comments, stage the changed files and create a
       commit:
       ```
       git add <changed files>
       git commit -m "$(cat <<'EOF'
       address PR review comments
       EOF
       )"
       ```

    ## Guidelines

    - Only fix issues that are clearly actionable from the review comment.
    - If a comment is ambiguous or requires design decisions beyond a simple
      fix, skip it and note it in your final summary.
    - Do NOT push or create new PRs — only apply local fixes and commit.
    - Preserve existing code style and formatting conventions.
    - If a fix would break tests, flag it but still apply the change so the
      author can review it.

    ## Output

    After completing all fixes, output a summary:

    ## Fixes Applied

    For each comment addressed:
    - **File**: `path/to/file.ex:line`
    - **Comment**: (brief summary of what the reviewer said)
    - **Fix**: (brief description of what was changed)

    ## Skipped Comments

    List any comments that were skipped and why.
    """
  end
end
