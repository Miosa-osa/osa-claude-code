defmodule ClaudeCode.Commands.PerfIssue do
  @moduledoc """
  Performance issue reporting command — disabled stub.

  Ported from: src/commands/perf-issue/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  Performance issue reporting is an internal Anthropic tool and is not
  available in public builds. This module retains the command slot.
  """

  def name, do: "perf-issue"
  def description, do: "Report a performance issue"
  def enabled?, do: false
  def hidden?, do: true

  @doc "Disabled — always returns a notice."
  @spec run() :: {:ok, String.t()}
  def run,
    do: {:ok, "The perf-issue command is disabled. Use /feedback to report issues."}
end
