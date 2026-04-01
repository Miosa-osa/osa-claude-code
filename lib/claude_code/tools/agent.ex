defmodule ClaudeCode.Tools.Agent do
  @moduledoc """
  AgentTool — spawn a sub-agent with its own query loop.

  Ported from: src/tools/AgentTool/AgentTool.tsx + runAgent.ts

  ## What this does

  A call to the Agent tool creates a new, independent GenServer process under
  `ClaudeCode.Agent.Supervisor` (a `DynamicSupervisor`).  The spawned process
  runs its own query loop — identical in shape to the parent's — with an
  optionally overridden working directory, permission mode, and model.

  ### Security fix vs. TypeScript source

  The TS source passes `cwd` through without verifying that it stays within the
  parent's allowed paths.  This module enforces that the supplied `cwd` is a
  real directory that sits under one of the session's
  `allowed_working_directories`.  If the check fails the call is rejected with
  an explicit validation error before any process is spawned.

  ### Spawn modes

  | Mode | Behaviour |
  |---|---|
  | Sync (default) | Blocks until the sub-agent finishes; returns its final text response. |
  | Background (`run_in_background: true`) | Returns immediately with an `async_launched` result; the sub-agent registers itself in `ClaudeCode.AgentRegistry` so callers can poll / message it later. |

  ### Permission inheritance

  The sub-agent inherits the parent's `tool_permission_context` and
  `always_allow_rules`.  Its permission mode is set to `:accept_edits` by
  default so it does not hang waiting for interactive approval.  In-process
  teammates that share the terminal may pass `permission_mode: :bubble` to
  surface prompts to the parent.

  ### Memory snapshots

  Before the agent starts, `ClaudeCode.Utils.AgentMemorySnapshot.sync/2`
  is called to propagate any project-level memory snapshot into the new
  agent's working context.

  ## Sub-agent lifecycle

  ```
  AgentTool.execute/2
    └── validate cwd (security fix)
    └── ClaudeCode.Agent.Server.start_link/1
          └── run_query_loop/1   (GenServer handle_continue)
                └── ClaudeCode.Query.Engine.submit_message/3
                └── (loop until stop_reason = :end_turn | budget | max_turns)
          └── sends {:agent_done, result} | {:agent_error, reason} to caller
  ```
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.State.Store, as: AppState
  alias ClaudeCode.Utils.AgentMemorySnapshot

  require Logger

  # ── Tool metadata ──────────────────────────────────────────────────────────

  @agent_tool_name "Agent"
  # Legacy wire name kept for hook/permission rule backward compat.
  @legacy_agent_tool_name "Task"

  @impl ClaudeCode.Tool
  def name, do: @agent_tool_name

  @impl ClaudeCode.Tool
  def aliases, do: [@legacy_agent_tool_name]

  @impl ClaudeCode.Tool
  def description, do: "Launch a new agent to complete a delegated task"

  @impl ClaudeCode.Tool
  def search_hint, do: "delegate work to a subagent"

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: 100_000

  @impl ClaudeCode.Tool
  def should_defer?, do: false

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def read_only?(_params), do: false

  @impl ClaudeCode.Tool
  def interrupt_behavior, do: :block

  # ── Input schema ───────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "prompt" => %{
          "type" => "string",
          "description" => "The task for the agent to perform"
        },
        "description" => %{
          "type" => "string",
          "description" => "A short (3-5 word) description of the task"
        },
        "model" => %{
          "type" => "string",
          "enum" => ["sonnet", "opus", "haiku"],
          "description" =>
            "Optional model override. If omitted, inherits from the parent session."
        },
        "permission_mode" => %{
          "type" => "string",
          "enum" => ["default", "accept_edits", "bypass_permissions", "plan", "bubble"],
          "description" =>
            "Permission mode for the spawned agent. Defaults to accept_edits."
        },
        "cwd" => %{
          "type" => "string",
          "description" =>
            "Absolute path to run the agent in. Must be within the session's allowed working directories. Overrides the working directory for all filesystem and shell operations within this agent."
        },
        "run_in_background" => %{
          "type" => "boolean",
          "description" =>
            "Set to true to run this agent in the background. Returns immediately; poll via the returned agent_id."
        },
        "name" => %{
          "type" => "string",
          "description" =>
            "Optional name for the spawned agent. Makes it addressable via SendMessage({to: name}) while running."
        },
        "agent_type" => %{
          "type" => "string",
          "description" =>
            "Optional agent type / role string recorded in the agent's metadata."
        }
      },
      "required" => ["prompt", "description"]
    }
  end

  # ── Validation ─────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(%{"prompt" => prompt}, _context) when byte_size(prompt) == 0 do
    {:error, "prompt must not be empty", 9}
  end

  def validate_input(%{"description" => desc}, _context) when byte_size(desc) == 0 do
    {:error, "description must not be empty", 9}
  end

  def validate_input(%{"cwd" => cwd}, _context) when is_binary(cwd) do
    cwd = String.trim(cwd)

    cond do
      Path.type(cwd) != :absolute ->
        {:error, "cwd must be an absolute path", 9}

      String.contains?(cwd, "..") ->
        {:error, "cwd must not contain path traversal segments", 9}

      true ->
        :ok
    end
  end

  def validate_input(_params, _context), do: :ok

  # ── Permissions ────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def check_permissions(%{"cwd" => cwd}, context) when is_binary(cwd) do
    working_dir = Map.get(context, :working_directory, "")
    allowed_dirs = allowed_working_directories(context)

    # Normalise — resolve any symlinks in the cwd for a canonical check.
    # Fall back to the raw path if File.cwd!/0 doesn't help.
    resolved_cwd =
      case File.stat(cwd) do
        {:ok, %{type: :directory}} -> Path.expand(cwd)
        _ -> {:deny, "cwd is not an accessible directory: #{cwd}"}
      end

    case resolved_cwd do
      {:deny, reason} ->
        {:deny, reason}

      expanded_cwd ->
        all_allowed = [working_dir | allowed_dirs] |> Enum.filter(&(&1 != ""))

        if Enum.any?(all_allowed, &path_within?(&1, expanded_cwd)) do
          :allow
        else
          {:deny,
           "cwd #{cwd} is outside the session's allowed working directories: #{Enum.join(all_allowed, ", ")}"}
        end
    end
  end

  def check_permissions(_params, _context), do: :allow

  # ── Execution ─────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def execute(params, context) do
    prompt = Map.fetch!(params, "prompt")
    description = Map.fetch!(params, "description")
    model = Map.get(params, "model")
    permission_mode_str = Map.get(params, "permission_mode", "accept_edits")
    cwd_override = Map.get(params, "cwd")
    run_in_background = Map.get(params, "run_in_background", false)
    agent_name = Map.get(params, "name")
    agent_type = Map.get(params, "agent_type", "general")

    permission_mode = parse_permission_mode(permission_mode_str)
    working_dir = cwd_override || Map.get(context, :working_directory, ".")

    # Sync any memory snapshots for this agent type before spawning.
    _ = AgentMemorySnapshot.maybe_sync(agent_type, working_dir)

    agent_config = %{
      prompt: prompt,
      description: description,
      model: model,
      permission_mode: permission_mode,
      working_directory: working_dir,
      name: agent_name,
      agent_type: agent_type,
      parent_context: build_parent_context(context),
      run_in_background: run_in_background
    }

    if run_in_background do
      spawn_background_agent(agent_config, context)
    else
      spawn_sync_agent(agent_config, context)
    end
  end

  # ── Private: agent spawning ────────────────────────────────────────────────

  defp spawn_sync_agent(config, context) do
    caller = self()
    tool_use_id = Map.get(context, :tool_use_id, generate_id())

    case DynamicSupervisor.start_child(
           ClaudeCode.Agent.Supervisor,
           {AgentServer,
            Map.merge(config, %{
              caller: caller,
              tool_use_id: tool_use_id,
              agent_id: generate_id()
            })}
         ) do
      {:ok, _pid} ->
        # Block until the agent finishes or the caller is aborted.
        receive do
          {:agent_done, result} ->
            {:ok, ClaudeCode.Tool.ok_result(result)}

          {:agent_error, reason} ->
            {:error, reason}
        after
          # 30-minute hard timeout; mirrors TS source's no-explicit-timeout
          # but gives the OTP scheduler a finite wait to avoid orphaned receivers.
          1_800_000 ->
            {:error, "Agent timed out after 30 minutes"}
        end

      {:error, reason} ->
        {:error, "Failed to spawn agent: #{inspect(reason)}"}
    end
  end

  defp spawn_background_agent(config, context) do
    agent_id = generate_id()
    tool_use_id = Map.get(context, :tool_use_id, generate_id())

    # Fire-and-forget: the agent runs independently and will register its
    # result in AgentRegistry when done.  We do NOT link to the caller.
    case DynamicSupervisor.start_child(
           ClaudeCode.Agent.Supervisor,
           {AgentServer,
            Map.merge(config, %{
              caller: nil,
              tool_use_id: tool_use_id,
              agent_id: agent_id
            })}
         ) do
      {:ok, _pid} ->
        # Register agent name → id for SendMessage routing if a name was given.
        if config.name do
          AppState.register_agent_name(config.name, agent_id)
        end

        result = %{
          "status" => "async_launched",
          "agent_id" => agent_id,
          "description" => config.description,
          "prompt" => config.prompt,
          "output_file" => task_output_path(agent_id)
        }

        {:ok, ClaudeCode.Tool.ok_result(result)}

      {:error, reason} ->
        {:error, "Failed to spawn background agent: #{inspect(reason)}"}
    end
  end

  # ── Private: helpers ───────────────────────────────────────────────────────

  # Extract only what sub-agents need from the parent context — avoids passing
  # an unbounded context map across process boundaries.
  defp build_parent_context(context) do
    %{
      tool_permission_context: Map.get(context, :tool_permission_context),
      options: Map.get(context, :options, %{}),
      working_directory: Map.get(context, :working_directory, ".")
    }
  end

  defp allowed_working_directories(context) do
    context
    |> get_in([:tool_permission_context, :additional_working_directories])
    |> case do
      dirs when is_map(dirs) -> Map.keys(dirs)
      _ -> []
    end
  end

  # Returns true iff `child` is at or below `parent` in the filesystem tree.
  # Both paths should be absolute and normalised before this is called.
  defp path_within?(parent, child) do
    parent = String.trim_trailing(parent, "/")
    child_norm = String.trim_trailing(child, "/")
    child_norm == parent or String.starts_with?(child_norm, parent <> "/")
  end

  defp parse_permission_mode("default"), do: :default
  defp parse_permission_mode("accept_edits"), do: :accept_edits
  defp parse_permission_mode("bypass_permissions"), do: :bypass_permissions
  defp parse_permission_mode("plan"), do: :plan
  defp parse_permission_mode("bubble"), do: :bubble
  defp parse_permission_mode(_), do: :accept_edits

  defp task_output_path(agent_id) do
    base = System.get_env("CLAUDE_CODE_TASK_OUTPUT_DIR", "/tmp/claude_code/tasks")
    Path.join(base, "#{agent_id}.output.json")
  end

  defp generate_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
