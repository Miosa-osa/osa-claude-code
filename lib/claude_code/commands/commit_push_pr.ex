defmodule ClaudeCode.Commands.CommitPushPr do
  @moduledoc """
  Commit + push + open PR command.

  Ported from: src/commands/commit-push-pr.ts

  Builds a multi-step prompt that instructs the model to:
    1. Create a new branch if on the default branch (prefixed with the
       current UNIX user name).
    2. Create a commit with a HEREDOC-formatted message including optional
       attribution text.
    3. Push to origin.
    4. Create or update a GitHub pull request via `gh pr create` / `gh pr edit`,
       using a HEREDOC body with Summary + Test plan sections.
    5. (Optional) Post the PR URL to a Slack channel when configured.

  The default branch is determined by `ClaudeCode.Utils.Git.default_branch/0`,
  which queries `git remote show origin` or falls back to `"main"`.

  Additional user instructions passed as `args` are appended to the prompt
  so the model can follow them when choosing titles, branches, etc.
  """

  @behaviour ClaudeCode.Commands.Command

  alias ClaudeCode.Utils.CommitAttribution
  alias ClaudeCode.Utils.Git

  @allowed_tools [
    "Bash(git checkout --branch:*)",
    "Bash(git checkout -b:*)",
    "Bash(git add:*)",
    "Bash(git status:*)",
    "Bash(git push:*)",
    "Bash(git commit:*)",
    "Bash(gh pr create:*)",
    "Bash(gh pr edit:*)",
    "Bash(gh pr view:*)",
    "Bash(gh pr merge:*)",
    "ToolSearch",
    "mcp__slack__send_message",
    "mcp__claude_ai_Slack__slack_send_message"
  ]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/commit-push-pr"

  @impl true
  def description, do: "Commit, push, and open a PR"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    default_branch = Git.default_branch()
    commit_attribution = CommitAttribution.get_commit_attribution()
    pr_attribution = CommitAttribution.get_pr_attribution(context)

    prompt = build_prompt(default_branch, commit_attribution, pr_attribution)

    full_prompt =
      case args && String.trim(args) do
        trimmed when is_binary(trimmed) and trimmed != "" ->
          prompt <> "\n\n## Additional instructions from user\n\n#{trimmed}"

        _ ->
          prompt
      end

    case execute_shell_commands(full_prompt, context) do
      {:ok, final_prompt} ->
        {:prompt,
         %{
           content: [%{type: "text", text: final_prompt}],
           allowed_tools: @allowed_tools,
           progress_message: "creating commit and PR"
         }}

      {:error, reason} ->
        {:error, "Failed to build commit-push-pr prompt: #{reason}"}
    end
  end

  # ── Public helpers ────────────────────────────────────────────────────────

  @doc "Returns the list of tools this command may invoke."
  def allowed_tools, do: @allowed_tools

  # ── Private ───────────────────────────────────────────────────────────────

  defp build_prompt(default_branch, commit_attribution, pr_attribution) do
    commit_attr_line =
      case commit_attribution do
        nil -> ""
        "" -> ""
        text -> "\n\n#{text}"
      end

    pr_attr_line =
      case pr_attribution do
        nil -> ""
        "" -> ""
        text -> "\n\n#{text}"
      end

    # Read username from environment — SAFEUSER takes precedence over USER.
    safe_user = System.get_env("SAFEUSER", "")
    username = System.get_env("USER", "")

    """
    ## Context

    - `SAFEUSER`: #{safe_user}
    - `whoami`: #{username}
    - `git status`: !`git status`
    - `git diff HEAD`: !`git diff HEAD`
    - `git branch --show-current`: !`git branch --show-current`
    - `git diff #{default_branch}...HEAD`: !`git diff #{default_branch}...HEAD`
    - `gh pr view --json number 2>/dev/null || true`: !`gh pr view --json number 2>/dev/null || true`

    ## Git Safety Protocol

    - NEVER update the git config
    - NEVER run destructive/irreversible git commands (like push --force, hard reset, etc) unless the user explicitly requests them
    - NEVER skip hooks (--no-verify, --no-gpg-sign, etc) unless the user explicitly requests it
    - NEVER run force push to main/master, warn the user if they request it
    - Do not commit files that likely contain secrets (.env, credentials.json, etc)
    - Never use git commands with the -i flag (like git rebase -i or git add -i) since they require interactive input which is not supported

    ## Your task

    Analyze all changes that will be included in the pull request, making sure to look at all relevant commits (NOT just the latest commit, but ALL commits that will be included in the pull request from the git diff #{default_branch}...HEAD output above).

    Based on the above changes:
    1. Create a new branch if on #{default_branch} (use SAFEUSER from context above for the branch name prefix, falling back to whoami if SAFEUSER is empty, e.g., `username/feature-name`)
    2. Create a single commit with an appropriate message using heredoc syntax#{if commit_attr_line != "", do: ", ending with the attribution text shown in the example below", else: ""}:
    ```
    git commit -m "$(cat <<'EOF'
    Commit message here.#{commit_attr_line}
    EOF
    )"
    ```
    3. Push the branch to origin
    4. If a PR already exists for this branch (check the gh pr view output above), update the PR title and body using `gh pr edit` to reflect the current diff and add `--add-reviewer anthropics/claude-code`. Otherwise, create a pull request using `gh pr create` with heredoc syntax for the body and `--reviewer anthropics/claude-code`.
       - IMPORTANT: Keep PR titles short (under 70 characters). Use the body for details.
    ```
    gh pr create --title "Short, descriptive title" --body "$(cat <<'EOF'
    ## Summary
    <1-3 bullet points>

    ## Test plan
    [Bulleted markdown checklist of TODOs for testing the pull request...]

    ## Changelog
    <!-- CHANGELOG:START -->
    [If this PR contains user-facing changes, add a changelog entry here. Otherwise, remove this section.]
    <!-- CHANGELOG:END -->#{pr_attr_line}
    EOF
    )"
    ```

    You have the capability to call multiple tools in a single response. You MUST do all of the above in a single message.

    5. After creating/updating the PR, check if the user's CLAUDE.md mentions posting to Slack channels. If it does, use ToolSearch to search for "slack send message" tools. If ToolSearch finds a Slack tool, ask the user if they'd like you to post the PR URL to the relevant Slack channel. Only post if the user confirms. If ToolSearch returns no results or errors, skip this step silently—do not mention the failure, do not attempt workarounds, and do not try alternative approaches.

    Return the PR URL when you're done, so the user can see it.
    """
  end

  defp execute_shell_commands(prompt, _context) do
    resolved =
      Regex.replace(~r/!\`([^`]+)\`/, prompt, fn _full, cmd ->
        case System.cmd("sh", ["-c", cmd], stderr_to_stdout: true) do
          {output, 0} -> String.trim_trailing(output)
          {output, _} -> "(error running `#{cmd}`: #{String.trim(output)})"
        end
      end)

    {:ok, resolved}
  end
end
