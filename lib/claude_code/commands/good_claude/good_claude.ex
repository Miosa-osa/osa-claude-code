defmodule ClaudeCode.Commands.GoodClaude do
  @moduledoc """
  Good Claude feedback command — disabled stub.

  Ported from: src/commands/good-claude/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  Positive reinforcement feedback is collected via a different internal
  mechanism. This command slot is kept for registry completeness.
  """

  def name, do: "good-claude"
  def description, do: "Submit positive feedback about a response"
  def enabled?, do: false
  def hidden?, do: true

  @doc "Disabled — always returns a notice."
  @spec run() :: {:ok, String.t()}
  def run, do: {:ok, "The good-claude command is disabled."}
end
