defmodule ClaudeCode.Commands.Env do
  @moduledoc """
  Environment info display command — disabled stub.

  Ported from: src/commands/env/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  This command is intentionally hidden and disabled. The module is retained
  so the command slot is recognised by the registry.
  """

  def name, do: "env"
  def description, do: "Show environment info"
  def enabled?, do: false
  def hidden?, do: true

  @doc "Run returns a disabled notice (should not be reachable in normal usage)."
  @spec run() :: {:ok, String.t()}
  def run do
    {:ok, "The env command is disabled."}
  end
end
