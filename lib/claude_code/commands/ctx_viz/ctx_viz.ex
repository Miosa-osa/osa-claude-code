defmodule ClaudeCode.Commands.CtxViz do
  @moduledoc """
  Context visualization command — disabled stub.

  Ported from: src/commands/ctx_viz/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  The `ctx_viz` command (slash name `/ctx-viz`) exposes a visual breakdown of
  how the current context window is used.  The feature was not yet completed
  at the time of the source snapshot — the directory exists and the command
  slot is reserved, but the implementation was not shipped.

  Context visualization capability is available through the `/context` command
  (`ClaudeCode.Commands.Context`).  This module retains the `ctx-viz` command
  slot and delegates visualization work to that command when re-enabled.

  ## When re-enabled

  The command was intended to:

  1. Collect token-count breakdowns for each section of the active context
     window: system prompt, tools, compacted history, live messages.
  2. Render a bar-chart or table showing relative proportions.
  3. Optionally accept a `--json` flag to emit machine-readable JSON for
     tooling integration.

  ## Availability

  * Disabled by default (`isEnabled: () => false`).
  * Hidden from help output (`isHidden: true`).
  * Set `CTX_VIZ_ENABLED=1` to re-enable the slot (the `execute/2`
    implementation still needs to be filled in).
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/ctx-viz"

  @impl true
  def description, do: "Visualize context window token usage"

  @impl true
  def aliases, do: []

  @impl true
  def execute(_args, _context) do
    {:error, "The ctx-viz command is disabled."}
  end

  # ── Availability ─────────────────────────────────────────────────────────

  @doc "Returns `true` only when the `CTX_VIZ_ENABLED` environment variable is set."
  @spec enabled?() :: boolean()
  def enabled?, do: System.get_env("CTX_VIZ_ENABLED") in ["1", "true", "yes"]

  @doc "Hidden from help output unless explicitly enabled."
  @spec hidden?() :: boolean()
  def hidden?, do: not enabled?()

  @doc "Delegates to `ClaudeCode.Commands.ContextViz.run/3` when called programmatically."
  @spec run(list(), String.t(), String.t() | nil) :: any()
  def run(messages, model, system_prompt \\ nil) do
    ClaudeCode.Commands.ContextViz.run(messages, model, system_prompt)
  end
end
