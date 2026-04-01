defmodule ClaudeCode.Tools.ExitPlanMode do
  @moduledoc """
  Exit plan mode and present the implementation plan for user approval.

  Ported from: src/tools/ExitPlanModeTool/ExitPlanModeV2Tool.ts

  The model calls this tool when it has finished exploring the codebase and is
  ready to present its plan.  The tool:

  1. Validates that the session is currently in `:plan` mode.
  2. Restores the permission mode to whatever it was before `EnterPlanMode` was
     called (stored in `:pre_plan_mode`).
  3. Reads the optional plan text passed as `plan_content` or falls back to
     reading the plan file from `~/.claude/plans/<session_id>.md` when
     `ClaudeCode.Utils.Plans` is available.
  4. Returns the plan text in the tool result so the model knows it was approved.

  ## Permission behaviour

  The tool uses `{:ask, "Exit plan mode?"}` as its default permission result so
  that non-agent callers always trigger a user confirmation dialog.
  Agent callers (`context.agent_id` set) bypass the prompt and exit plan mode
  automatically — the agent is supervised by the main thread.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.State.Store

  @impl ClaudeCode.Tool
  def name, do: "ExitPlanMode"

  @impl ClaudeCode.Tool
  def description do
    "Prompts the user to exit plan mode and start coding"
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "plan_content" => %{
          "type" => "string",
          "description" =>
            "The implementation plan text. If omitted the plan file on disk is used."
        },
        "allowed_prompts" => %{
          "type" => "array",
          "description" =>
            "Prompt-based permissions needed to implement the plan (optional).",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "tool" => %{"type" => "string"},
              "prompt" => %{"type" => "string"}
            },
            "required" => ["tool", "prompt"]
          }
        }
      }
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(_params, context) do
    permission_ctx = Map.get(context, :tool_permission_context, %{})
    mode = Map.get(permission_ctx, :mode, :default)

    if mode != :plan and not Map.get(context, :agent_id) do
      {:error,
       "You are not in plan mode. This tool is only for exiting plan mode after writing a plan. " <>
         "If your plan was already approved, continue with implementation.",
       1}
    else
      :ok
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, context) do
    if Map.get(context, :agent_id) do
      # Agents exit plan mode automatically.
      :allow
    else
      {:ask, "Exit plan mode?"}
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    plan_content = Map.get(params, "plan_content") || read_plan_file(context)
    is_agent = not is_nil(Map.get(context, :agent_id))

    Store.update_state(fn state ->
      restore_mode = get_in(state.tool_permission_context, [:pre_plan_mode]) || :default

      updated_ctx =
        state.tool_permission_context
        |> Map.put(:mode, restore_mode)
        |> Map.delete(:pre_plan_mode)

      %{state | tool_permission_context: updated_ctx}
    end)

    result_text = build_result_text(plan_content, is_agent)
    {:ok, ClaudeCode.Tool.ok_result(result_text)}
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: false

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "present plan for approval and start coding (plan mode only)"

  # ── Private ───────────────────────────────────────────────────────────────────

  defp read_plan_file(_context) do
    # Attempt to read a plan file from ~/.claude/plans/.  This mirrors the TS
    # source which uses getPlan(context.agentId).  We use a best-effort read
    # and return nil when nothing is found so the tool result degrades cleanly.
    plan_dir = Path.join([System.get_env("HOME", "~"), ".claude", "plans"])

    with {:ok, files} <- File.ls(plan_dir),
         [first | _] <- Enum.filter(files, &String.ends_with?(&1, ".md")) do
      case File.read(Path.join(plan_dir, first)) do
        {:ok, content} -> content
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp build_result_text(nil, _is_agent) do
    "User has approved exiting plan mode. You can now proceed."
  end

  defp build_result_text(_plan, true) do
    "User has approved the plan. There is nothing else needed from you now. Please respond with \"ok\""
  end

  defp build_result_text(plan, false) when plan != "" do
    """
    User has approved your plan. You can now start coding. Start with updating your todo list if applicable.

    ## Approved Plan:
    #{plan}
    """
  end

  defp build_result_text(_plan, false) do
    "User has approved exiting plan mode. You can now proceed."
  end
end
