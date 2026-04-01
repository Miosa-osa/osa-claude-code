defmodule ClaudeCode.Commands.PrComments do
  @moduledoc """
  PR comments command — fetches and displays comments from a GitHub pull
  request.

  Ported from: src/commands/pr_comments/index.ts

  Builds a prompt that instructs the model to:

  1. Use `gh pr view --json number,headRepository` to get the PR number and
     repository owner/name.
  2. Use `gh api /repos/{owner}/{repo}/issues/{number}/comments` for
     PR-level comments.
  3. Use `gh api /repos/{owner}/{repo}/pulls/{number}/comments` for code
     review comments. Pay attention to `body`, `diff_hunk`, `path`, `line`.
     If a comment references code, fetch it with:
     `gh api /repos/{owner}/{repo}/contents/{path}?ref={branch} | jq .content -r | base64 -d`
  4. Format all comments in a readable Markdown structure and return ONLY the
     formatted comments.

  The model is expected to return only the comment output — no additional
  explanatory prose.
  """

  @behaviour ClaudeCode.Commands.Command

  @allowed_tools [
    "Bash(gh pr view:*)",
    "Bash(gh api:*)",
    "Bash(jq:*)",
    "Bash(base64:*)"
  ]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/pr-comments"

  @impl true
  def description, do: "Get comments from a GitHub pull request"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, _context) do
    additional = case args && String.trim(args) do
      "" -> nil
      nil -> nil
      a -> a
    end

    prompt = build_prompt(additional)

    {:prompt,
     %{
       content: [%{type: "text", text: prompt}],
       allowed_tools: @allowed_tools,
       progress_message: "fetching PR comments"
     }}
  end

  # ── Public helpers ────────────────────────────────────────────────────────

  def allowed_tools, do: @allowed_tools

  # ── Private ───────────────────────────────────────────────────────────────

  defp build_prompt(additional) do
    extra = if additional, do: "\nAdditional user input: #{additional}", else: ""

    """
    You are an AI assistant integrated into a git-based version control system. Your task is to fetch and display comments from a GitHub pull request.

    Follow these steps:

    1. Use `gh pr view --json number,headRepository` to get the PR number and repository info
    2. Use `gh api /repos/{owner}/{repo}/issues/{number}/comments` to get PR-level comments
    3. Use `gh api /repos/{owner}/{repo}/pulls/{number}/comments` to get review comments. Pay particular attention to the following fields: `body`, `diff_hunk`, `path`, `line`, etc. If the comment references some code, consider fetching it using eg `gh api /repos/{owner}/{repo}/contents/{path}?ref={branch} | jq .content -r | base64 -d`
    4. Parse and format all comments in a readable way
    5. Return ONLY the formatted comments, with no additional text

    Format the comments as:

    ## Comments

    [For each comment thread:]
    - @author file.ts#line:
      ```diff
      [diff_hunk from the API response]
      ```
      > quoted comment text

      [any replies indented]

    If there are no comments, return "No comments found."

    Remember:
    1. Only show the actual comments, no explanatory text
    2. Include both PR-level and code review comments
    3. Preserve the threading/nesting of comment replies
    4. Show the file and line number context for code review comments
    5. Use jq to parse the JSON responses from the GitHub API
    #{extra}
    """
  end
end
