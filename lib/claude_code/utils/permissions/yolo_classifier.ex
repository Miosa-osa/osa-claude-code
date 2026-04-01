defmodule ClaudeCode.Utils.Permissions.YoloClassifier do
  @moduledoc """
  Auto-mode (YOLO) classifier — determines whether an action requires approval.

  Ported from: src/utils/permissions/yoloClassifier.ts

  In auto-mode the classifier is the primary decision-maker: it queries a
  side-channel LLM with the full conversation transcript and a structured
  tool-definition to decide whether to allow, ask, or deny a given tool call.

  This module also defines `YOLO_CLASSIFIER_TOOL_NAME` and exposes the
  `AutoModeRules` type used by the settings system.

  ## Auto-mode rules

  The user can customise three sections of the classifier system prompt:

  - `allow` — rules that describe actions to auto-allow
  - `soft_deny` — rules that describe actions to always ask about
  - `environment` — context rules about the user's environment

  ## Safe-tool allowlist

  Read-only and metadata-only tools are listed in `SAFE_YOLO_ALLOWLISTED_TOOLS`
  so the classifier can skip unnecessary API calls for them.
  """

  @yolo_classifier_tool_name "Classifier"

  # Tools that are always safe and skip classifier evaluation entirely.
  # Does NOT include write/edit tools — those are handled by the acceptEdits
  # fast path (allowed in CWD, classified outside CWD).
  @safe_yolo_allowlisted_tools MapSet.new([
    # Read-only file operations
    "Read",
    # Search / read-only
    "Grep",
    "Glob",
    "LSP",
    "ToolSearch",
    "ListMcpResourcesTool",
    "ReadMcpResourceTool",
    # Task management (metadata only)
    "TodoWrite",
    "TaskCreate",
    "TaskGet",
    "TaskUpdate",
    "TaskList",
    "TaskStop",
    "TaskOutput",
    # Plan mode / UI
    "AskUserQuestion",
    "EnterPlanMode",
    "ExitPlanMode",
    # Swarm coordination (internal mailbox/team state only)
    "TeamCreate",
    "TeamDelete",
    "SendMessage",
    # Misc safe
    "Sleep",
    # Internal classifier tool itself
    @yolo_classifier_tool_name
  ])

  @type auto_mode_rules :: %{
          allow: [String.t()],
          soft_deny: [String.t()],
          environment: [String.t()]
        }

  @type yolo_classifier_result :: %{
          decision: :allow | :ask | :deny,
          reason: String.t()
        }

  @doc "The name of the internal classifier tool used in auto-mode prompts."
  @spec tool_name() :: String.t()
  def tool_name, do: @yolo_classifier_tool_name

  @doc "Returns true if the tool is in the safe allowlist and skips classification."
  @spec auto_mode_allowlisted_tool?(String.t()) :: boolean()
  def auto_mode_allowlisted_tool?(tool_name) do
    MapSet.member?(@safe_yolo_allowlisted_tools, tool_name)
  end

  @doc """
  Formats a tool call for the classifier prompt.

  Returns a human-readable string describing the tool use so the classifier
  has full context when deciding.
  """
  @spec format_action_for_classifier(String.t(), map()) :: String.t()
  def format_action_for_classifier(tool_name, tool_input) do
    input_str =
      tool_input
      |> Jason.encode!(pretty: true)

    "Tool: #{tool_name}\nInput:\n#{input_str}"
  rescue
    _ -> "Tool: #{tool_name}\nInput: #{inspect(tool_input)}"
  end

  @doc """
  Classifies a YOLO action by querying the side-channel model.

  Returns `{:ok, result}` where `result.decision` is `:allow`, `:ask`, or
  `:deny`, or `{:error, reason}` on failure.

  In the TypeScript source this delegates to the `TRANSCRIPT_CLASSIFIER` side-
  channel query. Here we provide the structure for downstream integration.
  """
  @spec classify_yolo_action(String.t(), map(), map(), keyword()) ::
          {:ok, yolo_classifier_result()} | {:error, term()}
  def classify_yolo_action(tool_name, tool_input, _context, _opts \\ []) do
    # Auto-allowlisted tools skip the API call entirely
    if auto_mode_allowlisted_tool?(tool_name) do
      {:ok, %{decision: :allow, reason: "Tool is in the safe allowlist"}}
    else
      do_classify(tool_name, tool_input, _context)
    end
  end

  @doc """
  Returns the default auto-mode rules (empty allow, deny, and environment
  lists). These are the base rules before user customisation is applied.
  """
  @spec default_auto_mode_rules() :: auto_mode_rules()
  def default_auto_mode_rules do
    %{allow: [], soft_deny: [], environment: []}
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec do_classify(String.t(), map(), map()) ::
          {:ok, yolo_classifier_result()} | {:error, term()}
  defp do_classify(_tool_name, _tool_input, _context) do
    # Stub: the full TRANSCRIPT_CLASSIFIER query is Anthropic-internal.
    # External builds always ask for approval.
    {:ok, %{decision: :ask, reason: "Auto-mode classifier not enabled"}}
  end
end
