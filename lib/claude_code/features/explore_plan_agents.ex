defmodule ClaudeCode.Features.ExplorePlanAgents do
  @moduledoc """
  Built-in Explore and Plan sub-agents.

  Implements the `BUILTIN_EXPLORE_PLAN_AGENTS` feature flag from the original
  TypeScript source.

  ## Agents

  ### Explore agent

  Runs before the main task to perform targeted codebase investigation.  It
  uses a restricted tool set (Read, Grep, Glob, and read-only Bash) to map the
  parts of the codebase relevant to the user's task without modifying anything.
  Its findings are injected as a system-prompt prefix into the main query.

  ### Plan agent

  Produces a structured, human-readable plan for user confirmation before the
  main agent begins work.  It receives the task description plus any explore
  output and returns a markdown plan.  The caller is expected to present the
  plan to the user and wait for confirmation before proceeding.

  ## Guard

  Both agents only spawn when the `builtin_explore_plan_agents` feature flag is
  enabled.  Callers should check this with
  `ClaudeCode.Features.Flags.enabled?(:builtin_explore_plan_agents)` or use the
  `run_explore_if_enabled/3` / `run_plan_if_enabled/3` helpers directly.

  ## Tool restrictions

  Explore agents use the read-only tool subset:
  - Read, Grep, Glob
  - Bash (ls, find, cat, stat, wc, head, tail, tree; never writes)

  Plan agents use no tools — they reason from the context provided to them.
  """

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.Features.Flags
  alias ClaudeCode.Services.API.Auth

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type explore_result :: %{
          summary: String.t(),
          relevant_files: [String.t()],
          key_patterns: [String.t()]
        }

  @type plan_result :: %{
          plan_markdown: String.t(),
          steps: [String.t()],
          risks: [String.t()]
        }

  @type agent_opts :: %{
          optional(:model) => String.t(),
          optional(:auth) => Auth.t(),
          optional(:working_directory) => String.t(),
          optional(:timeout_ms) => pos_integer()
        }

  # Sync wait timeout for explore/plan — these block the main flow.
  @default_timeout_ms 120_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Run the explore agent synchronously if the feature flag is enabled.

  Returns `{:ok, explore_result}` on success, `{:skip, :flag_disabled}` when
  the flag is off, or `{:error, reason}` on failure.

  ## Parameters

  - `task` — the user's task description (used to focus the investigation)
  - `working_directory` — project root to explore
  - `opts` — `agent_opts` map
  """
  @spec run_explore_if_enabled(String.t(), String.t(), agent_opts()) ::
          {:ok, explore_result()} | {:skip, :flag_disabled} | {:error, term()}
  def run_explore_if_enabled(task, working_directory, opts \\ %{}) do
    if Flags.enabled?(:builtin_explore_plan_agents) do
      run_explore(task, working_directory, opts)
    else
      {:skip, :flag_disabled}
    end
  end

  @doc """
  Run the plan agent synchronously if the feature flag is enabled.

  Returns `{:ok, plan_result}` on success, `{:skip, :flag_disabled}` when the
  flag is off, or `{:error, reason}` on failure.

  ## Parameters

  - `task` — the user's task description
  - `explore_context` — output from a prior explore run (or empty string)
  - `opts` — `agent_opts` map
  """
  @spec run_plan_if_enabled(String.t(), String.t(), agent_opts()) ::
          {:ok, plan_result()} | {:skip, :flag_disabled} | {:error, term()}
  def run_plan_if_enabled(task, explore_context \\ "", opts \\ %{}) do
    if Flags.enabled?(:builtin_explore_plan_agents) do
      run_plan(task, explore_context, opts)
    else
      {:skip, :flag_disabled}
    end
  end

  @doc """
  Build the explore prompt for the explore agent.
  """
  @spec build_explore_prompt(String.t(), String.t()) :: String.t()
  def build_explore_prompt(task, working_directory) do
    """
    You are an explore sub-agent. Your job is to investigate the codebase at
    `#{working_directory}` to gather context relevant to the following task:

    ## Task

    #{task}

    ## Your job

    1. Identify the files, modules, and patterns most relevant to this task.
    2. Look for existing implementations you should build on or avoid duplicating.
    3. Note any constraints, conventions, or pitfalls visible from the code.

    ## Tool restrictions

    You may only use: Read, Grep, Glob, and read-only Bash commands (ls, find,
    cat, stat, wc, head, tail, tree). Never write files or run mutating commands.

    ## Output format

    Reply with a JSON object on a single line, no markdown fences:

    {"summary":"...","relevant_files":["..."],"key_patterns":["..."]}

    - `summary`: 2–4 sentences describing the relevant codebase structure
    - `relevant_files`: list of absolute paths to the most relevant files (max 20)
    - `key_patterns`: list of strings naming design patterns or conventions found

    Reply with ONLY the JSON object, nothing else.
    """
    |> String.trim()
  end

  @doc """
  Build the plan prompt for the plan agent.
  """
  @spec build_plan_prompt(String.t(), String.t()) :: String.t()
  def build_plan_prompt(task, explore_context) do
    explore_section =
      if explore_context && explore_context != "" do
        "\n\n## Codebase exploration findings\n\n#{explore_context}"
      else
        ""
      end

    """
    You are a plan sub-agent. Your job is to produce a clear, actionable
    implementation plan for the following task before any code is written.
    #{explore_section}

    ## Task

    #{task}

    ## Your job

    Produce a structured plan that:
    1. Breaks the work into clear, ordered steps
    2. Calls out any risks or uncertainties
    3. Notes any decisions the user should confirm before you proceed

    ## Output format

    Reply with a JSON object on a single line, no markdown fences:

    {"plan_markdown":"...","steps":["..."],"risks":["..."]}

    - `plan_markdown`: the full plan as a markdown string (use \\n for newlines)
    - `steps`: ordered list of high-level step strings (max 10)
    - `risks`: list of risks or open questions (may be empty)

    Reply with ONLY the JSON object, nothing else.
    """
    |> String.trim()
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Read-only tool definitions passed to the explore agent.
  # Plan agents receive an empty tool list — they reason from context only.
  @explore_tools [
    %{
      "name" => "Read",
      "description" => "Read a file",
      "input_schema" => %{"type" => "object", "properties" => %{"file_path" => %{"type" => "string"}}, "required" => ["file_path"]}
    },
    %{
      "name" => "Grep",
      "description" => "Search file contents",
      "input_schema" => %{"type" => "object", "properties" => %{"pattern" => %{"type" => "string"}, "path" => %{"type" => "string"}}, "required" => ["pattern"]}
    },
    %{
      "name" => "Glob",
      "description" => "Find files by pattern",
      "input_schema" => %{"type" => "object", "properties" => %{"pattern" => %{"type" => "string"}}, "required" => ["pattern"]}
    },
    %{
      "name" => "Bash",
      "description" => "Run read-only shell commands (ls, find, cat, stat, wc, head, tail, tree)",
      "input_schema" => %{"type" => "object", "properties" => %{"command" => %{"type" => "string"}}, "required" => ["command"]}
    }
  ]

  defp run_explore(task, working_directory, opts) do
    prompt = build_explore_prompt(task, working_directory)
    run_sync_agent(prompt, @explore_tools, "Explore codebase", working_directory, opts,
      &parse_explore_result/1)
  end

  defp run_plan(task, explore_context, opts) do
    working_directory = Map.get(opts, :working_directory, ".")
    prompt = build_plan_prompt(task, explore_context)
    run_sync_agent(prompt, [], "Produce implementation plan", working_directory, opts,
      &parse_plan_result/1)
  end

  defp run_sync_agent(prompt, tools, description, working_directory, opts, parser) do
    caller = self()
    agent_id = generate_id()
    auth = Map.get(opts, :auth) || Auth.from_env()
    model = Map.get(opts, :model)
    timeout = Map.get(opts, :timeout_ms, @default_timeout_ms)

    agent_config = %{
      agent_id: agent_id,
      prompt: prompt,
      description: description,
      model: model,
      permission_mode: :bypass_permissions,
      working_directory: working_directory,
      caller: caller,
      parent_context: %{
        options: %{
          auth: auth,
          model: model || "claude-sonnet-4-5"
        }
      },
      tools: tools,
      run_in_background: false,
      agent_type: "explore_plan"
    }

    case DynamicSupervisor.start_child(
           ClaudeCode.Agent.Supervisor,
           {AgentServer, agent_config}
         ) do
      {:ok, _pid} ->
        receive do
          {:agent_done, raw} ->
            case parser.(raw) do
              {:ok, result} ->
                {:ok, result}

              {:error, :invalid_response} ->
                Logger.warning(
                  "[ExplorePlanAgents] agent_id=#{agent_id} unparseable result: #{inspect(raw)}"
                )
                {:error, :invalid_response}
            end

          {:agent_error, reason} ->
            Logger.warning("[ExplorePlanAgents] agent_id=#{agent_id} error: #{inspect(reason)}")
            {:error, reason}
        after
          timeout ->
            Logger.warning("[ExplorePlanAgents] agent_id=#{agent_id} timed out after #{timeout}ms")
            {:error, :timeout}
        end

      {:error, reason} ->
        Logger.error("[ExplorePlanAgents] spawn failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp parse_explore_result(raw) do
    with {:ok, decoded} <- Jason.decode(String.trim(raw)),
         summary when is_binary(summary) <- Map.get(decoded, "summary"),
         files when is_list(files) <- Map.get(decoded, "relevant_files", []),
         patterns when is_list(patterns) <- Map.get(decoded, "key_patterns", []) do
      {:ok,
       %{
         summary: summary,
         relevant_files: Enum.filter(files, &is_binary/1),
         key_patterns: Enum.filter(patterns, &is_binary/1)
       }}
    else
      _ -> {:error, :invalid_response}
    end
  end

  defp parse_plan_result(raw) do
    with {:ok, decoded} <- Jason.decode(String.trim(raw)),
         markdown when is_binary(markdown) <- Map.get(decoded, "plan_markdown"),
         steps when is_list(steps) <- Map.get(decoded, "steps", []),
         risks when is_list(risks) <- Map.get(decoded, "risks", []) do
      {:ok,
       %{
         plan_markdown: markdown,
         steps: Enum.filter(steps, &is_binary/1),
         risks: Enum.filter(risks, &is_binary/1)
       }}
    else
      _ -> {:error, :invalid_response}
    end
  end

  defp generate_id do
    :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
  end
end
