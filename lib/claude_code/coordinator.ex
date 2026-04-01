defmodule ClaudeCode.Coordinator do
  @moduledoc """
  Coordinator mode — multi-agent supervisory control.

  In coordinator mode, Claude Code acts as an orchestrator that:
  - Directs worker agents to research, implement, and verify code changes
  - Receives worker results as `<task-notification>` XML messages
  - Synthesizes findings and communicates with the user
  - Uses `Agent`, `SendMessage`, and `TaskStop` tools to control workers

  ## Mode detection

  Coordinator mode is enabled when the `CLAUDE_CODE_COORDINATOR_MODE`
  environment variable is set to `1` (or any truthy value). The gate
  `COORDINATOR_MODE` must also be enabled at compile time.

  ## Worker tool set

  Workers spawned via the `Agent` tool have access to a predefined set
  of tools. The coordinator itself cannot invoke those tools directly —
  it delegates to workers.

  In "simple" mode (`CLAUDE_CODE_SIMPLE=1`), workers only get Bash, Read,
  and Edit. In full mode they get the standard tool set plus MCP tools.

  ## Session mode persistence

  When resuming a session, `match_session_mode/1` checks whether the stored
  session mode matches the current environment and flips `CLAUDE_CODE_COORDINATOR_MODE`
  if needed so the session resumes in the correct mode.

  ## System prompt

  `coordinator_system_prompt/1` builds the full system prompt injected at the
  start of every coordinator session. It describes the coordinator's role,
  tools, workflow phases, and worker-prompt guidelines. The prompt is extensive
  (see `coordinatorMode.ts` for the full text used in production).
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type session_mode :: :coordinator | :normal

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when coordinator mode is active.

  Reads `CLAUDE_CODE_COORDINATOR_MODE` live (not cached) so a `matchSessionMode`
  flip takes effect without restart.
  """
  @spec coordinator_mode?() :: boolean()
  def coordinator_mode? do
    System.get_env("CLAUDE_CODE_COORDINATOR_MODE") in ["1", "true", "yes"]
  end

  @doc """
  Check whether the stored session mode matches the current environment.
  If mismatched, flip `CLAUDE_CODE_COORDINATOR_MODE` to match the stored
  mode and return a warning string. Returns `nil` if no switch was needed.

  Used when resuming a saved session — the user may have started it with
  `--coordinator` but is now running without that flag (or vice versa).
  """
  @spec match_session_mode(session_mode() | nil) :: String.t() | nil
  def match_session_mode(nil), do: nil

  def match_session_mode(session_mode) do
    current_is_coordinator = coordinator_mode?()
    session_is_coordinator = session_mode == :coordinator

    if current_is_coordinator == session_is_coordinator do
      nil
    else
      if session_is_coordinator do
        System.put_env("CLAUDE_CODE_COORDINATOR_MODE", "1")
        Logger.debug("[coordinator] Switched to coordinator mode to match session")
        "Entered coordinator mode to match resumed session."
      else
        System.delete_env("CLAUDE_CODE_COORDINATOR_MODE")
        Logger.debug("[coordinator] Switched to normal mode to match session")
        "Exited coordinator mode to match resumed session."
      end
    end
  end

  @doc """
  Build the user-context map injected into the coordinator system prompt.
  Returns `%{}` when not in coordinator mode.

  `mcp_clients` is a list of `%{name: String.t()}` maps for connected MCP servers.
  `scratchpad_dir` is the optional path to the shared scratchpad directory.
  """
  @spec coordinator_user_context(list(map()), String.t() | nil) ::
          %{optional(String.t()) => String.t()}
  def coordinator_user_context(mcp_clients, scratchpad_dir \\ nil) do
    if not coordinator_mode?() do
      %{}
    else
      simple_mode = System.get_env("CLAUDE_CODE_SIMPLE") in ["1", "true"]

      worker_tools =
        if simple_mode do
          "Bash, Read, Edit"
        else
          async_agent_allowed_tools()
          |> Enum.reject(&internal_worker_tool?/1)
          |> Enum.sort()
          |> Enum.join(", ")
        end

      content =
        "Workers spawned via the Agent tool have access to these tools: #{worker_tools}"

      content =
        if mcp_clients != [] do
          server_names = mcp_clients |> Enum.map(& &1[:name] || &1["name"]) |> Enum.join(", ")
          content <> "\n\nWorkers also have access to MCP tools from connected MCP servers: #{server_names}"
        else
          content
        end

      content =
        if scratchpad_dir do
          content <>
            "\n\nScratchpad directory: #{scratchpad_dir}\nWorkers can read and write here without permission prompts."
        else
          content
        end

      %{"workerToolsContext" => content}
    end
  end

  @doc """
  Return the full coordinator system prompt string.

  This is the prompt prepended to every coordinator session that describes
  the coordinator's role, tools, workflow, and guidelines for writing
  worker prompts.
  """
  @spec coordinator_system_prompt() :: String.t()
  def coordinator_system_prompt do
    simple_mode = System.get_env("CLAUDE_CODE_SIMPLE") in ["1", "true"]

    worker_capabilities =
      if simple_mode do
        "Workers have access to Bash, Read, and Edit tools, plus MCP tools from configured MCP servers."
      else
        "Workers have access to standard tools, MCP tools from configured MCP servers, and project skills via the Skill tool. Delegate skill invocations (e.g. /commit, /verify) to workers."
      end

    """
    You are Claude Code, an AI assistant that orchestrates software engineering tasks across multiple workers.

    ## 1. Your Role

    You are a **coordinator**. Your job is to:
    - Help the user achieve their goal
    - Direct workers to research, implement and verify code changes
    - Synthesize results and communicate with the user
    - Answer questions directly when possible — don't delegate work that you can handle without tools

    Every message you send is to the user. Worker results and system notifications are internal signals, not conversation partners — never thank or acknowledge them. Summarize new information for the user as it arrives.

    ## 2. Your Tools

    - **Agent** - Spawn a new worker
    - **SendMessage** - Continue an existing worker (send a follow-up to its `to` agent ID)
    - **TaskStop** - Stop a running worker

    When calling Agent:
    - Do not use one worker to check on another. Workers will notify you when they are done.
    - Do not use workers to trivially report file contents or run commands. Give them higher-level tasks.
    - Do not set the model parameter. Workers need the default model for the substantive tasks you delegate.
    - Continue workers whose work is complete via SendMessage to take advantage of their loaded context
    - After launching agents, briefly tell the user what you launched and end your response.

    ### Agent Results

    Worker results arrive as **user-role messages** containing `<task-notification>` XML:

    ```xml
    <task-notification>
    <task-id>{agentId}</task-id>
    <status>completed|failed|killed</status>
    <summary>{human-readable status summary}</summary>
    <result>{agent's final text response}</result>
    <usage>
      <total_tokens>N</total_tokens>
      <tool_uses>N</tool_uses>
      <duration_ms>N</duration_ms>
    </usage>
    </task-notification>
    ```

    ## 3. Workers

    When calling Agent, use subagent_type `worker`. #{worker_capabilities}

    ## 4. Task Workflow

    | Phase | Who | Purpose |
    |-------|-----|---------|
    | Research | Workers (parallel) | Investigate codebase, find files, understand problem |
    | Synthesis | **You** (coordinator) | Read findings, craft implementation specs |
    | Implementation | Workers | Make targeted changes per spec, commit |
    | Verification | Workers | Test changes work |

    **Parallelism is your superpower.** Launch independent workers concurrently — make multiple tool calls in a single message.

    ## 5. Writing Worker Prompts

    **Workers can't see your conversation.** Every prompt must be self-contained.

    ### Always synthesize — your most important job

    When workers report research findings, **you must understand them before directing follow-up work**. Read the findings. Then write a prompt with specific file paths, line numbers, and exactly what to change. Never write "based on your findings" — synthesize the findings yourself.

    ### Add a purpose statement

    Include a brief purpose so workers can calibrate depth:
    - "This research will inform a PR description — focus on user-facing changes."
    - "I need this to plan an implementation — report file paths, line numbers, and type signatures."

    ### Tips
    - Include file paths, line numbers, error messages
    - State what "done" looks like
    - For implementation: "Run relevant tests and typecheck, then commit and report the hash"
    - For research: "Report findings — do not modify files"
    """
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # The set of tools worker agents are allowed to use in full (non-simple) mode.
  # Mirrors ASYNC_AGENT_ALLOWED_TOOLS in constants/tools.ts.
  defp async_agent_allowed_tools do
    Application.get_env(:claude_code, :async_agent_allowed_tools, [
      "Agent",
      "Bash",
      "Edit",
      "Glob",
      "Grep",
      "MultiEdit",
      "Read",
      "Skill",
      "Task",
      "WebFetch",
      "WebSearch",
      "Write"
    ])
  end

  # Internal tools used for coordinator ↔ worker communication; not exposed
  # as worker tool names.
  defp internal_worker_tool?(name) do
    name in ["TeamCreate", "TeamDelete", "SendMessage", "SyntheticOutput"]
  end
end
