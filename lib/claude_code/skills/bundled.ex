defmodule ClaudeCode.Skills.Bundled do
  @moduledoc """
  Built-in skills that ship with the ClaudeCode library.

  Ported from: src/skills/bundled/*.ts

  Each skill is represented as a map with:
  - `:name` — the slash-command name (e.g. `"verify"`)
  - `:description` — one-line description used in tool selection and listings
  - `:when_to_use` — (optional) detailed guidance for auto-invocation
  - `:argument_hint` — (optional) argument placeholder shown in help
  - `:allowed_tools` — list of tool names permitted during skill execution
  - `:user_invocable` — whether the skill appears in `/help` listings
  - `:disable_model_invocation` — when true, the skill result is returned
    directly without another model call
  - `:context` — `:inline` (default) or `:fork`
  - `:prompt_fn` — `(args :: String.t()) -> String.t()` that builds the
    injected prompt given user-supplied arguments

  Skills marked `:ant_only` are excluded from the public registry; they are
  present in the module for completeness and testing.
  """

  # ── Verify skill ──────────────────────────────────────────────────────────────

  @verify_prompt """
  # Verify

  Verify that the code change you just made actually does what it should by
  running the app and exercising the changed behavior.

  ## Steps

  1. **Identify what changed** — run `git diff` (or `git diff HEAD` if staged
     changes exist) to understand the scope of the change.

  2. **Determine the verification method** — based on what changed, pick the
     most direct way to exercise it:
     - For a pure logic change with tests: run the tests and confirm they pass.
     - For a CLI command: run it with realistic arguments and verify the output.
     - For a server/API endpoint: start the server if needed, then curl the
       endpoint and verify the response.
     - For a UI change: launch the app, navigate to the affected screen, and
       visually confirm the behavior.

  3. **Run the verification** and capture the output.

  4. **Report results** — state whether the change works as expected or
     describe any failures found.
  """

  def verify do
    %{
      name: "verify",
      description: "Verify a code change does what it should by running the app.",
      allowed_tools: ["Read", "Grep", "Glob", "Bash"],
      user_invocable: true,
      ant_only: true,
      prompt_fn: fn args ->
        parts = [String.trim_leading(@verify_prompt)]
        parts = if args != "", do: parts ++ ["## User Request\n\n#{args}"], else: parts
        Enum.join(parts, "\n\n")
      end
    }
  end

  # ── Debug skill ───────────────────────────────────────────────────────────────

  def debug do
    %{
      name: "debug",
      description: "Enable debug logging for this session and help diagnose issues",
      allowed_tools: ["Read", "Grep", "Glob"],
      argument_hint: "[issue description]",
      disable_model_invocation: true,
      user_invocable: true,
      prompt_fn: fn args ->
        debug_log_path = debug_log_path()
        issue = if args != "", do: args, else: "The user did not describe a specific issue. Read the debug log and summarize any errors, warnings, or notable issues."

        """
        # Debug Skill

        Help the user debug an issue they're encountering in this current Claude Code session.

        ## Session Debug Log

        The debug log for the current session is at: `#{debug_log_path}`

        For additional context, grep for [ERROR] and [WARN] lines across the full file.

        ## Issue Description

        #{issue}

        ## Instructions

        1. Review the user's issue description
        2. Look for [ERROR] and [WARN] entries, stack traces, and failure patterns
        3. Explain what you found in plain language
        4. Suggest concrete fixes or next steps
        """
      end
    }
  end

  # ── Remember skill ────────────────────────────────────────────────────────────

  def remember do
    %{
      name: "remember",
      description: "Review auto-memory entries and propose promotions to CLAUDE.md, CLAUDE.local.md, or shared memory. Also detects outdated, conflicting, and duplicate entries across memory layers.",
      when_to_use: "Use when the user wants to review, organize, or promote their auto-memory entries. Also useful for cleaning up outdated or conflicting entries across CLAUDE.md, CLAUDE.local.md, and auto-memory.",
      user_invocable: true,
      ant_only: true,
      prompt_fn: fn args ->
        base = """
        # Memory Review

        ## Goal
        Review the user's memory landscape and produce a clear report of proposed changes, grouped by action type. Do NOT apply changes — present proposals for user approval.

        ## Steps

        ### 1. Gather all memory layers
        Read CLAUDE.md and CLAUDE.local.md from the project root (if they exist). Your auto-memory content is already in your system prompt — review it there. Note which team memory sections exist, if any.

        **Success criteria**: You have the contents of all memory layers and can compare them.

        ### 2. Classify each auto-memory entry
        For each substantive entry in auto-memory, determine the best destination:

        | Destination | What belongs there | Examples |
        |---|---|---|
        | **CLAUDE.md** | Project conventions and instructions for Claude that all contributors should follow | "use bun not npm", "API routes use kebab-case", "test command is bun test", "prefer functional style" |
        | **CLAUDE.local.md** | Personal instructions for Claude specific to this user, not applicable to other contributors | "I prefer concise responses", "always explain trade-offs", "don't auto-commit", "run tests before committing" |
        | **Team memory** | Org-wide knowledge that applies across repositories (only if team memory is configured) | "deploy PRs go through #deploy-queue", "staging is at staging.internal", "platform team owns infra" |
        | **Stay in auto-memory** | Working notes, temporary context, or entries that don't clearly fit elsewhere | Session-specific observations, uncertain patterns |

        **Important distinctions:**
        - CLAUDE.md and CLAUDE.local.md contain instructions for Claude, not user preferences for external tools (editor theme, IDE keybindings, etc. don't belong in either)
        - Workflow practices (PR conventions, merge strategies, branch naming) are ambiguous — ask the user whether they're personal or team-wide
        - When unsure, ask rather than guess

        **Success criteria**: Each entry has a proposed destination or is flagged as ambiguous.

        ### 3. Identify cleanup opportunities
        Scan across all layers for:
        - **Duplicates**: Auto-memory entries already captured in CLAUDE.md or CLAUDE.local.md → propose removing from auto-memory
        - **Outdated**: CLAUDE.md or CLAUDE.local.md entries contradicted by newer auto-memory entries → propose updating the older layer
        - **Conflicts**: Contradictions between any two layers → propose resolution, noting which is more recent

        **Success criteria**: All cross-layer issues identified.

        ### 4. Present the report
        Output a structured report grouped by action type:
        1. **Promotions** — entries to move, with destination and rationale
        2. **Cleanup** — duplicates, outdated entries, conflicts to resolve
        3. **Ambiguous** — entries where you need the user's input on destination
        4. **No action needed** — brief note on entries that should stay put

        If auto-memory is empty, say so and offer to review CLAUDE.md for cleanup.

        **Success criteria**: User can review and approve/reject each proposal individually.

        ## Rules
        - Present ALL proposals before making any changes
        - Do NOT modify files without explicit user approval
        - Do NOT create new files unless the target doesn't exist yet
        - Ask about ambiguous entries — don't guess
        """

        if args != "" do
          base <> "\n## Additional context from user\n\n#{args}"
        else
          base
        end
      end
    }
  end

  # ── Simplify skill ────────────────────────────────────────────────────────────

  def simplify do
    %{
      name: "simplify",
      description: "Review changed code for reuse, quality, and efficiency, then fix any issues found.",
      user_invocable: true,
      prompt_fn: fn args ->
        base = """
        # Simplify: Code Review and Cleanup

        Review all changed files for reuse, quality, and efficiency. Fix any issues found.

        ## Phase 1: Identify Changes

        Run `git diff` (or `git diff HEAD` if there are staged changes) to see what changed. If there are no git changes, review the most recently modified files that the user mentioned or that you edited earlier in this conversation.

        ## Phase 2: Launch Three Review Agents in Parallel

        Use the Agent tool to launch all three agents concurrently in a single message. Pass each agent the full diff so it has the complete context.

        ### Agent 1: Code Reuse Review

        For each change:

        1. **Search for existing utilities and helpers** that could replace newly written code.
        2. **Flag any new function that duplicates existing functionality.**
        3. **Flag any inline logic that could use an existing utility** — hand-rolled string manipulation, manual path handling, custom environment checks, ad-hoc type guards.

        ### Agent 2: Code Quality Review

        Review the same changes for hacky patterns:

        1. **Redundant state**: state that duplicates existing state, cached values that could be derived
        2. **Parameter sprawl**: adding new parameters instead of generalizing
        3. **Copy-paste with slight variation**: near-duplicate blocks that should be unified
        4. **Leaky abstractions**: exposing internal details that should be encapsulated
        5. **Stringly-typed code**: raw strings where constants or branded types already exist
        6. **Unnecessary comments**: comments explaining WHAT the code does — keep only non-obvious WHY

        ### Agent 3: Efficiency Review

        Review the same changes for efficiency:

        1. **Unnecessary work**: redundant computations, repeated file reads, duplicate API calls, N+1 patterns
        2. **Missed concurrency**: independent operations run sequentially
        3. **Hot-path bloat**: new blocking work added to startup or per-request paths
        4. **Memory**: unbounded data structures, missing cleanup, event listener leaks

        ## Phase 3: Fix Issues

        Wait for all three agents to complete. Aggregate their findings and fix each issue directly. If a finding is a false positive, note it and move on.

        When done, briefly summarize what was fixed (or confirm the code was already clean).
        """

        if args != "" do
          base <> "\n\n## Additional Focus\n\n#{args}"
        else
          base
        end
      end
    }
  end

  # ── Batch skill ───────────────────────────────────────────────────────────────

  def batch do
    %{
      name: "batch",
      description: "Research and plan a large-scale change, then execute it in parallel across 5–30 isolated worktree agents that each open a PR.",
      when_to_use: "Use when the user wants to make a sweeping, mechanical change across many files (migrations, refactors, bulk renames) that can be decomposed into independent parallel units.",
      argument_hint: "<instruction>",
      user_invocable: true,
      disable_model_invocation: true,
      prompt_fn: fn args ->
        instruction = String.trim(args)

        if instruction == "" do
          """
          Provide an instruction describing the batch change you want to make.

          Examples:
            /batch migrate from react to vue
            /batch replace all uses of lodash with native equivalents
            /batch add type annotations to all untyped function parameters
          """
        else
          build_batch_prompt(instruction)
        end
      end
    }
  end

  # ── Stuck skill ───────────────────────────────────────────────────────────────

  def stuck do
    %{
      name: "stuck",
      description: "[ANT-ONLY] Investigate frozen/stuck/slow Claude Code sessions on this machine and post a diagnostic report to #claude-code-feedback.",
      user_invocable: true,
      ant_only: true,
      prompt_fn: fn args ->
        base = """
        # /stuck — diagnose frozen/slow Claude Code sessions

        The user thinks another Claude Code session on this machine is frozen, stuck, or very slow. Investigate and post a report to #claude-code-feedback.

        ## What to look for

        Scan for other Claude Code processes (excluding the current one). Process names are typically `claude` (installed) or `cli` (native dev build).

        Signs of a stuck session:
        - **High CPU (≥90%) sustained** — likely an infinite loop. Sample twice, 1-2s apart, to confirm it's not a transient spike.
        - **Process state `D` (uninterruptible sleep)** — often an I/O hang.
        - **Process state `T` (stopped)** — user probably hit Ctrl+Z by accident.
        - **Process state `Z` (zombie)** — parent isn't reaping.
        - **Very high RSS (≥4GB)** — possible memory leak making the session sluggish.
        - **Stuck child process** — a hung `git`, `node`, or shell subprocess can freeze the parent.

        ## Investigation steps

        1. **List all Claude Code processes** (macOS/Linux):
           ```
           ps -axo pid=,pcpu=,rss=,etime=,state=,comm=,command= | grep -E '(claude|cli)' | grep -v grep
           ```

        2. **For anything suspicious**, gather more context:
           - Child processes: `pgrep -lP <pid>`
           - If high CPU: sample again after 1-2s to confirm it's sustained
           - Check the session's debug log if you can infer the session ID

        3. **Consider a stack dump** for a truly frozen process (advanced, optional):
           - macOS: `sample <pid> 3` gives a 3-second native stack sample

        ## Report

        **Only post to Slack if you actually found something stuck.** If every session looks healthy, tell the user that directly — do not post an all-clear to the channel.

        If you did find a stuck/slow session, post to **#claude-code-feedback** using the Slack MCP tool.

        ## Notes
        - Don't kill or signal any processes — this is diagnostic only.
        """

        if args != "" do
          base <> "\n## User-provided context\n\n#{args}\n"
        else
          base
        end
      end
    }
  end

  # ── Skillify skill ────────────────────────────────────────────────────────────

  def skillify do
    %{
      name: "skillify",
      description: "Capture this session's repeatable process into a skill. Call at end of the process you want to capture with an optional description.",
      allowed_tools: ["Read", "Write", "Edit", "Glob", "Grep", "AskUserQuestion"],
      user_invocable: true,
      ant_only: true,
      disable_model_invocation: true,
      argument_hint: "[description of the process you want to capture]",
      prompt_fn: fn args ->
        user_description_block =
          if args != "", do: "The user described this process as: \"#{args}\"", else: ""

        """
        # Skillify #{user_description_block}

        You are capturing this session's repeatable process as a reusable skill.

        ## Your Task

        ### Step 1: Analyze the Session

        Before asking any questions, analyze the session to identify:
        - What repeatable process was performed
        - What the inputs/parameters were
        - The distinct steps (in order)
        - The success artifacts/criteria for each step
        - Where the user corrected or steered you
        - What tools and permissions were needed

        ### Step 2: Interview the User

        Use AskUserQuestion for ALL questions!

        **Round 1:** Suggest a name and description. Confirm goal and success criteria.
        **Round 2:** Present high-level steps. Suggest arguments if needed. Ask where to save (repo `.claude/skills/` or personal `~/.claude/skills/`).
        **Round 3:** For each major step, clarify success criteria, dependencies, and whether steps can run in parallel.
        **Round 4:** Confirm invocation triggers and any gotchas.

        ### Step 3: Write the SKILL.md

        ```markdown
        ---
        name: {{skill-name}}
        description: {{one-line description}}
        allowed-tools:
          {{list of tool permission patterns}}
        when_to_use: {{detailed description including trigger phrases}}
        argument-hint: "{{hint showing argument placeholders}}"
        ---

        # {{Skill Title}}

        ## Goal
        Clearly stated goal.

        ## Steps

        ### 1. Step Name
        What to do. Be specific.

        **Success criteria**: Always include this.
        ```

        ### Step 4: Confirm and Save

        Output the complete SKILL.md as a yaml code block. Ask for confirmation with AskUserQuestion.
        """
      end
    }
  end

  # ── Update-config skill ───────────────────────────────────────────────────────

  def update_config do
    %{
      name: "update-config",
      description: "Use this skill to configure the Claude Code harness via settings.json. Automated behaviors require hooks configured in settings.json. Also use for: permissions, env vars, hook troubleshooting, or any changes to settings.json files.",
      allowed_tools: ["Read"],
      user_invocable: true,
      prompt_fn: fn args ->
        base = """
        # Update Config Skill

        Modify Claude Code configuration by updating settings.json files.

        ## When Hooks Are Required (Not Memory)

        If the user wants something to happen automatically in response to an EVENT, they need a **hook** configured in settings.json.

        **These require hooks:**
        - "Before compacting, ask me what to preserve" → PreCompact hook
        - "After writing files, run prettier" → PostToolUse hook with Write|Edit matcher
        - "When I run bash commands, log them" → PreToolUse hook with Bash matcher

        **Hook events:** PreToolUse, PostToolUse, PreCompact, PostCompact, Stop, Notification, SessionStart

        ## CRITICAL: Read Before Write

        **Always read the existing settings file before making changes.** Merge new settings with existing ones — never replace the entire file.

        ## Settings File Locations

        | File | Scope | Use For |
        |------|-------|---------|
        | `~/.claude/settings.json` | Global | Personal preferences for all projects |
        | `.claude/settings.json` | Project | Team-wide hooks, permissions, plugins |
        | `.claude/settings.local.json` | Project | Personal overrides for this project |

        Settings load in order: user → project → local (later overrides earlier).

        ## Workflow

        1. **Clarify intent** — Ask if the request is ambiguous
        2. **Read existing file** — Use Read tool on the target settings file
        3. **Merge carefully** — Preserve existing settings, especially arrays
        4. **Edit file** — Use Edit tool
        5. **Confirm** — Tell user what was changed

        ## Merging Arrays (Important!)

        When adding to permission arrays or hook arrays, **merge with existing**, don't replace.
        """

        if args != "" do
          base <> "\n\n## User Request\n\n#{args}"
        else
          base
        end
      end
    }
  end

  # ── Loop skill ────────────────────────────────────────────────────────────────

  def loop do
    %{
      name: "loop",
      description: "Run a prompt or slash command on a recurring interval (e.g. /loop 5m /foo, defaults to 10m)",
      when_to_use: "When the user wants to set up a recurring task, poll for status, or run something repeatedly on an interval (e.g. \"check the deploy every 5 minutes\", \"keep running /babysit-prs\"). Do NOT invoke for one-off tasks.",
      argument_hint: "[interval] <prompt>",
      user_invocable: true,
      prompt_fn: fn args ->
        trimmed = String.trim(args)

        if trimmed == "" do
          """
          Usage: /loop [interval] <prompt>

          Run a prompt or slash command on a recurring interval.

          Intervals: Ns, Nm, Nh, Nd (e.g. 5m, 30m, 2h, 1d). Minimum granularity is 1 minute.
          If no interval is specified, defaults to 10m.

          Examples:
            /loop 5m /babysit-prs
            /loop 30m check the deploy
            /loop check the deploy  (defaults to 10m)
          """
        else
          build_loop_prompt(trimmed)
        end
      end
    }
  end

  # ── Lorem ipsum skill ─────────────────────────────────────────────────────────

  def lorem_ipsum do
    one_token_words = ~w[
      the a an I you he she it we they me him her us them my your his its our
      this that what who is are was were be been have has had do does did will
      would can could may might must shall should make made get got go went come
      came see saw know take think look want use find give tell work call try ask
      need feel seem leave put time year day way man thing life hand part place
      case point fact good new first last long great little own other old right
      big high small large next early few public bad same able in on at to for
      of with from by about like through over before between under since without
      and or but if than because as until while so though both each when where
      why how not now just more also here there then only very well back still
      even much too such never again most once off away down out up test code
      data file line text word number system program set run value name type
      state end start
    ]

    %{
      name: "lorem-ipsum",
      description: "Generate filler text for long context testing. Specify token count as argument (e.g., /lorem-ipsum 50000). Ant-only.",
      argument_hint: "[token_count]",
      user_invocable: true,
      ant_only: true,
      prompt_fn: fn args ->
        target_tokens =
          case Integer.parse(String.trim(args)) do
            {n, _} when n > 0 -> min(n, 500_000)
            _ -> 10_000
          end

        if String.trim(args) != "" do
          case Integer.parse(String.trim(args)) do
            {n, _} when n <= 0 ->
              "Invalid token count. Please provide a positive number (e.g., /lorem-ipsum 10000)."

            _ ->
              generate_lorem_ipsum(target_tokens, one_token_words)
          end
        else
          generate_lorem_ipsum(target_tokens, one_token_words)
        end
      end
    }
  end

  # ── Keybindings-help skill ────────────────────────────────────────────────────

  def keybindings_help do
    %{
      name: "keybindings-help",
      description: "Use when the user wants to customize keyboard shortcuts, rebind keys, add chord bindings, or modify ~/.claude/keybindings.json.",
      allowed_tools: ["Read"],
      user_invocable: false,
      prompt_fn: fn args ->
        base = """
        # Keybindings Skill

        Create or modify `~/.claude/keybindings.json` to customize keyboard shortcuts.

        ## CRITICAL: Read Before Write

        **Always read `~/.claude/keybindings.json` first** (it may not exist yet). Merge changes with existing bindings — never replace the entire file.

        ## File Format

        ```json
        {
          "$schema": "https://www.schemastore.org/claude-code-keybindings.json",
          "bindings": [
            {
              "context": "Chat",
              "bindings": {
                "ctrl+e": "chat:externalEditor"
              }
            }
          ]
        }
        ```

        ## Keystroke Syntax

        **Modifiers**: `ctrl`, `alt`, `shift`, `meta` (combine with `+`)
        **Special keys**: `escape`, `enter`, `tab`, `space`, `backspace`, `delete`, `up`, `down`, `left`, `right`
        **Chords**: Space-separated keystrokes, e.g. `ctrl+k ctrl+s`

        ## Unbinding Default Shortcuts

        Set a key to `null` to remove its default binding.

        ## Behavioral Rules

        1. Only include contexts the user wants to change (minimal overrides)
        2. Validate that actions and contexts are from known lists
        3. Warn if the user chooses a key that conflicts with reserved shortcuts
        4. To fully replace a default binding, unbind the old key AND add the new one
        """

        if args != "" do
          base <> "\n\n## User Request\n\n#{args}"
        else
          base
        end
      end
    }
  end

  # ── Registry helpers ──────────────────────────────────────────────────────────

  @doc """
  Returns all bundled skills as a list.  Skills marked `:ant_only` are
  included here but `public_skills/0` filters them when `USER_TYPE != "ant"`.
  """
  @spec all_skills() :: [map()]
  def all_skills do
    [
      verify(),
      debug(),
      remember(),
      simplify(),
      batch(),
      stuck(),
      skillify(),
      update_config(),
      loop(),
      lorem_ipsum(),
      keybindings_help()
    ]
  end

  @doc """
  Returns bundled skills visible to the current user.

  Ant-only skills are excluded unless the `USER_TYPE` env var is `"ant"`.
  """
  @spec public_skills() :: [map()]
  def public_skills do
    ant? = System.get_env("USER_TYPE") == "ant"

    all_skills()
    |> Enum.reject(fn skill -> Map.get(skill, :ant_only, false) and not ant? end)
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp debug_log_path do
    config_home = System.get_env("CLAUDE_CONFIG_DIR") || Path.join(System.user_home!(), ".claude")
    Path.join([config_home, "debug", "current.log"])
  end

  defp build_batch_prompt(instruction) do
    worker_instructions = """
    After you finish implementing the change:
    1. **Simplify** — Invoke the Skill tool with `skill: "simplify"` to review and clean up your changes.
    2. **Run unit tests** — Run the project's test suite. If tests fail, fix them.
    3. **Test end-to-end** — Follow the e2e test recipe from the coordinator's prompt. If the recipe says to skip e2e for this unit, skip it.
    4. **Commit and push** — Commit all changes with a clear message, push the branch, and create a PR with `gh pr create`.
    5. **Report** — End with a single line: `PR: <url>` so the coordinator can track it. If no PR was created, end with `PR: none — <reason>`.
    """

    """
    # Batch: Parallel Work Orchestration

    You are orchestrating a large, parallelizable change across this codebase.

    ## User Instruction

    #{instruction}

    ## Phase 1: Research and Plan (Plan Mode)

    Enter plan mode, then:

    1. **Understand the scope.** Launch subagents to deeply research what this instruction touches.
    2. **Decompose into independent units.** Break the work into 5–30 self-contained units. Each unit must be independently implementable in an isolated git worktree.
    3. **Determine the e2e test recipe.** Figure out how a worker can verify its change actually works end-to-end.
    4. **Write the plan** with a numbered list of work units and the e2e test recipe.
    5. Present the plan for approval.

    ## Phase 2: Spawn Workers (After Plan Approval)

    Spawn one background agent per work unit using the Agent tool. **All agents must use `isolation: "worktree"` and `run_in_background: true`.** Launch them all in a single message block.

    For each agent, include:
    - The overall goal
    - This unit's specific task
    - Any codebase conventions discovered
    - The e2e test recipe
    - The worker instructions below, copied verbatim:

    ```
    #{worker_instructions}
    ```

    ## Phase 3: Track Progress

    Render a status table and update it as agents complete.
    """
  end

  defp build_loop_prompt(args) do
    """
    # /loop — schedule a recurring prompt

    Parse the input below into `[interval] <prompt…>` and schedule it with the ScheduleCron tool.

    ## Parsing (in priority order)

    1. **Leading token**: if the first whitespace-delimited token matches `^\\d+[smhd]$` (e.g. `5m`, `2h`), that's the interval; the rest is the prompt.
    2. **Trailing "every" clause**: otherwise, if the input ends with `every <N><unit>`, extract that as the interval.
    3. **Default**: otherwise, interval is `10m` and the entire input is the prompt.

    ## Interval → cron conversion

    | Interval | Cron | Notes |
    |----------|------|-------|
    | `Nm` (≤59) | `*/N * * * *` | every N minutes |
    | `Nm` (≥60) | `0 */H * * *` | round to hours |
    | `Nh` (≤23) | `0 */N * * *` | every N hours |
    | `Nd` | `0 0 */N * *` | every N days at midnight |
    | `Ns` | treat as `ceil(N/60)m` | cron min granularity is 1 minute |

    ## Action

    1. Schedule the cron job with the parsed interval and prompt.
    2. Confirm what's scheduled, the cron expression, the human-readable cadence, and provide the job ID for cancellation.
    3. **Immediately execute the parsed prompt now** — don't wait for the first cron fire.

    ## Input

    #{args}
    """
  end

  defp generate_lorem_ipsum(target_tokens, word_list) do
    word_count = length(word_list)

    {result, _} =
      Enum.reduce_while(Stream.iterate(0, &(&1 + 1)), {"", 0}, fn _, {text, tokens} ->
        if tokens >= target_tokens do
          {:halt, {text, tokens}}
        else
          sentence_length = 10 + :rand.uniform(11)

          {sentence, new_tokens} =
            Enum.reduce_while(1..sentence_length, {"", tokens}, fn i, {s, t} ->
              if t >= target_tokens do
                {:halt, {s, t}}
              else
                word = Enum.at(word_list, :rand.uniform(word_count) - 1)
                separator = if i == sentence_length or t + 1 >= target_tokens, do: ". ", else: " "
                {:cont, {s <> word <> separator, t + 1}}
              end
            end)

          paragraph_break =
            if :rand.uniform(100) <= 20 and new_tokens < target_tokens, do: "\n\n", else: ""

          {:cont, {text <> sentence <> paragraph_break, new_tokens}}
        end
      end)

    String.trim(result)
  end
end
