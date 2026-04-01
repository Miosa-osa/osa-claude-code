defmodule ClaudeCode.Tools.EnterPlanMode do
  @moduledoc """
  Switch the current session into plan mode.

  Ported from: src/tools/EnterPlanModeTool/EnterPlanModeTool.ts

  In plan mode the model is constrained to read-only exploration — it must not
  write or edit files.  The permission mode stored in `ClaudeCode.State.Store`
  is set to `:plan`, which causes `ClaudeCode.Tools.Bash` and the file-writing
  tools to reject any write operations.

  Once the model has designed its implementation approach it calls
  `ExitPlanMode` to present the plan for user approval and resume normal
  execution.

  ## Permission behaviour

  - Any agent (sub-agent) calling this tool receives an error — plan mode is a
    main-thread-only concept.
  - The tool is denied when the session is already in plan mode.
  - The `:pre_plan_mode` key is stored in the permission context so that
    `ExitPlanMode` can restore the original mode on exit.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.State.Store

  @impl ClaudeCode.Tool
  def name, do: "EnterPlanMode"

  @impl ClaudeCode.Tool
  def description do
    """
    Request permission to enter plan mode for complex tasks that require
    exploration and design before any code is written.

    In plan mode you should:
    1. Thoroughly explore the codebase to understand existing patterns.
    2. Identify similar features and architectural approaches.
    3. Consider multiple approaches and their trade-offs.
    4. Use AskUserQuestion if you need to clarify the approach.
    5. Design a concrete implementation strategy.
    6. When ready, call ExitPlanMode to present your plan for approval.

    DO NOT write or edit any files while in plan mode.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{}
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(_params, context) do
    # Sub-agents cannot enter plan mode.
    if Map.get(context, :agent_id) do
      {:error, "EnterPlanMode cannot be used inside an agent context", 1}
    else
      :ok
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, context) do
    permission_ctx = Map.get(context, :tool_permission_context, %{})
    mode = Map.get(permission_ctx, :mode, :default)

    if mode == :plan do
      :deny
    else
      :allow
    end
  end

  @impl ClaudeCode.Tool
  def execute(_params, _context) do
    Store.update_state(fn state ->
      current_mode = get_in(state.tool_permission_context, [:mode]) || :default

      updated_ctx =
        state.tool_permission_context
        |> Map.put(:pre_plan_mode, current_mode)
        |> Map.put(:mode, :plan)

      %{state | tool_permission_context: updated_ctx}
    end)

    instructions = """
    Entered plan mode. You should now focus on exploring the codebase and designing an implementation approach.

    In plan mode, you should:
    1. Thoroughly explore the codebase to understand existing patterns
    2. Identify similar features and architectural approaches
    3. Consider multiple approaches and their trade-offs
    4. Use AskUserQuestion if you need to clarify the approach
    5. Design a concrete implementation strategy
    6. When ready, use ExitPlanMode to present your plan for approval

    Remember: DO NOT write or edit any files yet. This is a read-only exploration and planning phase.
    """

    {:ok, ClaudeCode.Tool.ok_result(instructions)}
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "switch to plan mode to design an approach before coding"
end
