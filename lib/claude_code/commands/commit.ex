defmodule ClaudeCode.Commands.Commit do
  @moduledoc """
  Git commit command — builds a structured prompt that instructs the model to
  stage relevant files and create a single commit using HEREDOC syntax.

  Ported from: src/commands/commit.ts

  The command gathers live context by running shell commands in the prompt
  template (git status, git diff HEAD, git branch, git log) and injects
  attribution text when the COMMIT_ATTRIBUTION feature is active.

  Allowed tools are restricted to the minimum set needed: git-add,
  git-status, git-commit.
  """

  @behaviour ClaudeCode.Commands.Command

  alias ClaudeCode.Utils.CommitAttribution

  @allowed_tools [
    "Bash(git add:*)",
    "Bash(git status:*)",
    "Bash(git commit:*)"
  ]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/commit"

  @impl true
  def description, do: "Create a git commit"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    attribution = CommitAttribution.get_commit_attribution()
    prompt = build_prompt(attribution)

    # Resolve any `!`-prefixed shell commands in the prompt template.
    case execute_shell_commands(prompt, context) do
      {:ok, final_prompt} ->
        {:prompt,
         %{
           content: [%{type: "text", text: final_prompt}],
           allowed_tools: @allowed_tools,
           progress_message: "creating commit",
           additional_args: args
         }}

      {:error, reason} ->
        {:error, "Failed to build commit prompt: #{reason}"}
    end
  end

  # ── Public helpers ────────────────────────────────────────────────────────

  @doc "Returns the list of tools the commit command may invoke."
  def allowed_tools, do: @allowed_tools

  # ── Private ───────────────────────────────────────────────────────────────

  defp build_prompt(attribution) do
    attribution_line =
      case attribution do
        nil -> ""
        "" -> ""
        text -> "\n\n#{text}"
      end

    """
    ## Context

    - Current git status: !`git status`
    - Current git diff (staged and unstaged changes): !`git diff HEAD`
    - Current branch: !`git branch --show-current`
    - Recent commits: !`git log --oneline -10`

    ## Git Safety Protocol

    - NEVER update the git config
    - NEVER skip hooks (--no-verify, --no-gpg-sign, etc) unless the user explicitly requests it
    - CRITICAL: ALWAYS create NEW commits. NEVER use git commit --amend, unless the user explicitly requests it
    - Do not commit files that likely contain secrets (.env, credentials.json, etc). Warn the user if they specifically request to commit those files
    - If there are no changes to commit (i.e., no untracked files and no modifications), do not create an empty commit
    - Never use git commands with the -i flag (like git rebase -i or git add -i) since they require interactive input which is not supported

    ## Your task

    Based on the above changes, create a single git commit:

    1. Analyze all staged changes and draft a commit message:
       - Look at the recent commits above to follow this repository's commit message style
       - Summarize the nature of the changes (new feature, enhancement, bug fix, refactoring, test, docs, etc.)
       - Ensure the message accurately reflects the changes and their purpose (i.e. "add" means a wholly new feature, "update" means an enhancement to an existing feature, "fix" means a bug fix, etc.)
       - Draft a concise (1-2 sentences) commit message that focuses on the "why" rather than the "what"

    2. Stage relevant files and create the commit using HEREDOC syntax:
    ```
    git commit -m "$(cat <<'EOF'
    Commit message here.#{attribution_line}
    EOF
    )"
    ```

    You have the capability to call multiple tools in a single response. Stage and create the commit using a single message. Do not use any other tools or do anything else. Do not send any other text or messages besides these tool calls.
    """
  end

  # Resolves `!`-prefixed shell command snippets embedded in the prompt.
  # Each line of the form `!`cmd`` is replaced with the stdout of running `cmd`
  # in a shell subprocess. Failures are replaced with an error note rather
  # than bubbling up, mirroring the TypeScript executeShellCommandsInPrompt
  # behaviour.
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
