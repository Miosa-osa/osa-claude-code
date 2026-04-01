defmodule ClaudeCode.Tools.REPL do
  @moduledoc """
  Interactive REPL execution environment.

  Ported from: src/tools/REPLTool/constants.ts and surrounding context.

  The REPL tool provides a persistent execution environment where the model
  can run multi-step scripts that span multiple primitive tool calls
  (FileRead, FileWrite, FileEdit, Glob, Grep, Bash, NotebookEdit, Agent)
  as a single logical unit.

  Key behaviours:
  - REPL mode is enabled when `CLAUDE_CODE_REPL=1` or `CLAUDE_REPL_MODE=1` is
    set in the environment, or when `USER_TYPE=ant` and
    `CLAUDE_CODE_ENTRYPOINT=cli`.  `CLAUDE_CODE_REPL=0` always disables it.
  - When REPL mode is on, the primitive tools (Bash, FileRead, etc.) are hidden
    from the model's direct tool list, forcing it to compose operations through
    this REPL interface.
  - The Elixir implementation executes REPL programs by sequentially dispatching
    each step to the appropriate tool module via `ClaudeCode.Tool.dispatch/4`.
  - Progress events are emitted per step so callers can stream live output.
  - The tool is always read-only at the capability level since it delegates
    mutability to its sub-tools.  Individual steps may be destructive — the
    sub-tool's own permission check governs each step.
  - REPL steps are executed in order; the output of each step is accumulated and
    returned together with per-step results.
  - Execution stops on the first step that returns an error unless
    `continue_on_error: true` is set in the step.

  ## Input shape

      %{
        "steps" => [
          %{
            "tool" => "Bash",
            "params" => %{"command" => "ls -la"},
            "continue_on_error" => false        # optional, default false
          }
        ]
      }

  ## Output shape

  A list of per-step results with their tool name, params, and output:

      [
        %{tool: "Bash", params: %{...}, result: "...", error: nil},
        ...
      ]
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  # Names of the primitive tools hidden from direct model use when REPL mode
  # is enabled.  Mirrors REPL_ONLY_TOOLS from constants.ts.
  @repl_only_tool_names ~w[
    Read
    Write
    Edit
    Glob
    Grep
    Bash
    NotebookEdit
    Agent
  ]

  # Maximum number of steps allowed in a single REPL program.
  @max_steps 50

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "REPL"

  @impl ClaudeCode.Tool
  def description do
    """
    Execute a sequence of tool calls as a single REPL program.

    REPL mode hides the individual primitive tools (Bash, Read, Write, Edit, \
    Glob, Grep, NotebookEdit, Agent) and lets you compose them into a script \
    that runs as one logical unit.

    Each step specifies a `tool` name and `params` map.  Steps execute in order; \
    the program stops on the first error unless `continue_on_error: true` is set \
    on that step.

    Available tools in REPL steps: #{Enum.join(@repl_only_tool_names, ", ")}.

    Maximum #{@max_steps} steps per invocation.

    ## Example

        {
          "steps": [
            {"tool": "Bash", "params": {"command": "ls -la /tmp"}},
            {"tool": "Read", "params": {"file_path": "/tmp/notes.txt"}}
          ]
        }
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "steps" => %{
          "type" => "array",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "tool" => %{
                "type" => "string",
                "description" => "The tool to invoke",
                "enum" => @repl_only_tool_names
              },
              "params" => %{
                "type" => "object",
                "description" => "Parameters to pass to the tool"
              },
              "continue_on_error" => %{
                "type" => "boolean",
                "description" =>
                  "If true, continue executing subsequent steps even if this step fails. " <>
                    "Default: false."
              }
            },
            "required" => ["tool", "params"]
          },
          "minItems" => 1,
          "maxItems" => @max_steps,
          "description" => "The list of tool steps to execute in order"
        }
      },
      "required" => ["steps"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"steps" => steps}, _context) when is_list(steps) do
    cond do
      steps == [] ->
        {:error, "steps must not be empty", 1}

      length(steps) > @max_steps ->
        {:error, "REPL programs are limited to #{@max_steps} steps", 2}

      true ->
        validate_steps(steps)
    end
  end

  def validate_input(_params, _context) do
    {:error, "steps array is required", 1}
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, _context) do
    # The sub-tools perform their own permission checks during execution.
    # This top-level check always passes; individual steps may still prompt.
    :allow
  end

  @impl ClaudeCode.Tool
  def execute(%{"steps" => steps}, context) do
    tool_modules = resolve_tool_modules(context)
    run_steps(steps, tool_modules, context)
  end

  @impl ClaudeCode.Tool
  def enabled? do
    repl_mode_enabled?()
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: false

  @impl ClaudeCode.Tool
  def read_only?(_params), do: false

  @impl ClaudeCode.Tool
  def search_hint, do: "run multi-step scripts combining file, bash, and agent tools"

  # ── Public helpers (used by session/tool registry) ────────────────────────────

  @doc """
  Return `true` when REPL mode is enabled.

  Mirrors `isReplModeEnabled()` from constants.ts.
  """
  @spec repl_mode_enabled?() :: boolean()
  def repl_mode_enabled? do
    cond do
      # Explicit opt-out wins
      System.get_env("CLAUDE_CODE_REPL") == "0" ->
        false

      # Explicit opt-in via legacy flag
      System.get_env("CLAUDE_REPL_MODE") in ["1", "true"] ->
        true

      # Ant-native CLI (default-on)
      System.get_env("USER_TYPE") == "ant" and
          System.get_env("CLAUDE_CODE_ENTRYPOINT") == "cli" ->
        true

      # Explicit REPL enable flag (non-zero truthy value)
      System.get_env("CLAUDE_CODE_REPL") in ["1", "true"] ->
        true

      true ->
        false
    end
  end

  @doc """
  Return the list of tool names that are hidden when REPL mode is on.
  """
  @spec repl_only_tool_names() :: [String.t()]
  def repl_only_tool_names, do: @repl_only_tool_names

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp validate_steps(steps) do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {step, idx}, _acc ->
      tool_name = Map.get(step, "tool")
      params = Map.get(step, "params")

      cond do
        not is_binary(tool_name) or tool_name == "" ->
          {:halt,
           {:error,
            "Step #{idx + 1}: 'tool' must be a non-empty string", 3}}

        tool_name not in @repl_only_tool_names ->
          {:halt,
           {:error,
            "Step #{idx + 1}: unknown tool '#{tool_name}'. " <>
              "Must be one of: #{Enum.join(@repl_only_tool_names, ", ")}",
            3}}

        not is_map(params) ->
          {:halt,
           {:error,
            "Step #{idx + 1}: 'params' must be an object", 3}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp resolve_tool_modules(context) do
    # Allow callers to inject a tool module list via context.
    # Falls back to the standard primitive tool set.
    refresh = get_in(context, [:options, :refresh_tools])

    if is_function(refresh, 0) do
      refresh.()
    else
      default_repl_tools()
    end
  end

  defp default_repl_tools do
    # Modules that correspond to REPL_ONLY_TOOLS
    [
      ClaudeCode.Tools.FileRead,
      ClaudeCode.Tools.FileWrite,
      ClaudeCode.Tools.FileEdit,
      ClaudeCode.Tools.Glob,
      ClaudeCode.Tools.Grep,
      ClaudeCode.Tools.Bash,
      ClaudeCode.Tools.NotebookEdit
      # ClaudeCode.Tools.Agent — included when available
    ]
    |> Enum.filter(&Code.ensure_loaded?/1)
  end

  defp run_steps(steps, tool_modules, context) do
    {step_results, _final_context} =
      Enum.reduce_while(steps, {[], context}, fn step, {acc_results, ctx} ->
        tool_name = Map.get(step, "tool")
        params = Map.get(step, "params", %{})
        continue_on_error = Map.get(step, "continue_on_error", false)

        step_result =
          case ClaudeCode.Tool.dispatch(tool_name, params, ctx, tool_modules) do
            {:ok, %{data: data}} ->
              %{
                tool: tool_name,
                params: params,
                result: format_step_output(data),
                error: nil
              }

            {:error, reason} ->
              %{
                tool: tool_name,
                params: params,
                result: nil,
                error: to_string(reason)
              }
          end

        results = acc_results ++ [step_result]

        if step_result.error != nil and not continue_on_error do
          {:halt, {results, ctx}}
        else
          {:cont, {results, ctx}}
        end
      end)

    output = format_repl_output(step_results)
    {:ok, ClaudeCode.Tool.ok_result(output)}
  end

  defp format_step_output(data) when is_binary(data), do: data
  defp format_step_output(data) when is_map(data), do: Jason.encode!(data)
  defp format_step_output(data), do: inspect(data)

  defp format_repl_output(step_results) do
    lines =
      step_results
      |> Enum.with_index(1)
      |> Enum.map(fn {step, idx} ->
        header = "--- Step #{idx}: #{step.tool} ---"

        body =
          cond do
            step.error ->
              "[ERROR] #{step.error}"

            step.result ->
              step.result

            true ->
              "(no output)"
          end

        "#{header}\n#{body}"
      end)

    Enum.join(lines, "\n\n")
  end
end
