defmodule ClaudeCode.Commands.Statusline do
  @moduledoc """
  Status line configuration command — sets up Claude Code's status line UI by
  delegating to a statusline-setup subagent.

  Ported from: src/commands/statusline.tsx

  The command type is "prompt" which means it injects text into the conversation
  rather than handling it locally. The prompt instructs Claude to create a
  subagent of type "statusline-setup" with the user-provided configuration.
  """

  @agent_tool_name "Agent"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "statusline"
  def description, do: "Set up Claude Code's status line UI"
  def progress_message, do: "setting up statusLine"
  def disable_non_interactive?, do: true

  @doc "Tools this prompt command is allowed to invoke."
  def allowed_tools do
    [
      @agent_tool_name,
      "Read(~/**)",
      "Edit(~/.claude/settings.json)"
    ]
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Prompt construction
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Build the prompt text to inject into the conversation.

  When `args` is blank the default prompt is used, otherwise the user's
  provided arguments become the configuration target.
  """
  @spec get_prompt(String.t()) :: [%{type: String.t(), text: String.t()}]
  def get_prompt(args \\ "") do
    prompt =
      case String.trim(args) do
        "" -> "Configure my statusLine from my shell PS1 configuration"
        trimmed -> trimmed
      end

    [
      %{
        type: "text",
        text:
          "Create an #{@agent_tool_name} with subagent_type \"statusline-setup\" and the prompt \"#{prompt}\""
      }
    ]
  end
end
