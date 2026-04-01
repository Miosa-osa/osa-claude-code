defmodule ClaudeCode.Commands.Issue do
  @moduledoc """
  Issue reporting command — disabled stub.

  Ported from: src/commands/issue/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  Issue reporting is handled through the `/feedback` command which opens
  the claude.ai feedback form. This module retains the command slot.
  """

  def name, do: "issue"
  def description, do: "Report an issue"
  def enabled?, do: false
  def hidden?, do: true

  @doc "Disabled — always returns a notice."
  @spec run() :: {:ok, String.t()}
  def run, do: {:ok, "The issue command is disabled. Use /feedback to submit feedback."}
end
