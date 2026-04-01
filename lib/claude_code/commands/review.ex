defmodule ClaudeCode.Commands.Review do
  @moduledoc """
  Code review command — builds a prompt that asks the model to analyze staged
  and unstaged changes and suggest improvements.

  Ported from: src/commands/review/ (index.ts declares the metadata; the
  UltrareviewCommand path is internal; the base review prompt is constructed
  here to match the TS command's intent).

  The command gathers live git context (status, diff HEAD, branch name, recent
  log) and injects it into a structured review prompt. The model is instructed
  to produce a structured code review report covering:

    - Correctness and logic
    - Security concerns
    - Performance issues
    - Maintainability and style
    - Test coverage

  Allowed tools are read-only: Bash(git …), Read, Glob, Grep, LS.
  """

  @behaviour ClaudeCode.Commands.Command

  @allowed_tools [
    "Bash(git diff:*)",
    "Bash(git status:*)",
    "Bash(git log:*)",
    "Bash(git show:*)",
    "Read",
    "Glob",
    "Grep",
    "LS"
  ]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/review"

  @impl true
  def description, do: "Review code changes with suggestions for improvement"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    focus = case args && String.trim(args) do
      "" -> nil
      nil -> nil
      f -> f
    end

    prompt = build_prompt(focus)

    case execute_shell_commands(prompt, context) do
      {:ok, final_prompt} ->
        {:prompt,
         %{
           content: [%{type: "text", text: final_prompt}],
           allowed_tools: @allowed_tools,
           progress_message: "reviewing code changes"
         }}

      {:error, reason} ->
        {:error, "Failed to build review prompt: #{reason}"}
    end
  end

  # ── Public helpers ────────────────────────────────────────────────────────

  def allowed_tools, do: @allowed_tools

  # ── Private ───────────────────────────────────────────────────────────────

  defp build_prompt(focus) do
    focus_section =
      if focus do
        "\n\n## Review focus\n\n#{focus}"
      else
        ""
      end

    """
    You are a senior software engineer performing a code review on the current
    branch changes.

    ## Context

    **Git status:**
    !`git status`

    **Modified files:**
    !`git diff --name-only HEAD`

    **Recent commits:**
    !`git log --oneline -10`

    **Full diff (staged and unstaged):**
    !`git diff HEAD`
    #{focus_section}

    ## Review objectives

    Analyze the diff above and produce a structured code review report. Use the
    file reading tools (Read, Glob, Grep) to explore context in the repository
    when needed to form accurate judgements. Do NOT write to any files.

    Structure your review as follows:

    ## Code Review Summary

    ### Overall: [APPROVED | NEEDS CHANGES | BLOCKED]

    ### Issues Found
    (Rank by severity. For each issue include the file path and line number if
    applicable.)

    1. [CRITICAL] `file:line` — description
    2. [MAJOR] `file:line` — description
    3. [MINOR] `file:line` — description

    ### Correctness
    - Logic errors, off-by-one, edge cases not handled, incorrect assumptions

    ### Security
    - Injection risks, auth bypasses, hardcoded secrets, insecure defaults

    ### Performance
    - N+1 queries, O(n²) loops, missing indexes, memory leaks

    ### Maintainability
    - Clear naming, single responsibility, DRY violations, dead code, missing
      comments for non-obvious logic

    ### Test Coverage
    - Missing tests for new code paths, untested edge cases

    ### Positive Notes
    - What was done well in this diff

    Be concise. Omit sections with nothing to report.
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
