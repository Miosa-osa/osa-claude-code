defmodule ClaudeCode.Commands.ContextViz do
  @moduledoc """
  Context visualization command — disabled stub.

  Ported from: src/commands/ctx_viz/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  Context visualization is exposed through the `/context` command
  (`ClaudeCode.Commands.Context`). This module retains the command slot.
  """

  def name, do: "ctx-viz"
  def description, do: "Visualize context window contents"
  def enabled?, do: false
  def hidden?, do: true

  @doc "Delegates to the context command."
  def run(messages, model, system_prompt \\ nil) do
    ClaudeCode.Commands.Context.run(messages, model, system_prompt)
  end
end
