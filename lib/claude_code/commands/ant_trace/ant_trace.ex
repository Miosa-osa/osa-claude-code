defmodule ClaudeCode.Commands.AntTrace do
  @moduledoc """
  Internal debug tracing command — disabled stub.

  Ported from: src/commands/ant-trace/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  The ant-trace command was an internal Anthropic-employee-only (`USER_TYPE=ant`)
  debug tool for enabling fine-grained execution tracing. All tracing
  infrastructure was removed or disabled before the public source snapshot was
  taken. The command slot is retained here for registry completeness and to
  reserve the name should the feature be re-enabled.

  ## Behaviour when re-enabled

  When active the command was expected to:

  1. Accept an optional trace verbosity level (e.g. `/ant-trace verbose`).
  2. Toggle or set a per-session tracing flag in `app_state`.
  3. Return an `{:ok, message}` confirming the current trace state.

  The command is gated on `USER_TYPE=ant` so it is never visible to regular
  users.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/ant-trace"

  @impl true
  def description, do: "Toggle internal debug tracing (ant-only)"

  @impl true
  def aliases, do: []

  @impl true
  def execute(_args, _context) do
    {:error, "The ant-trace command is disabled."}
  end

  # ── Availability ─────────────────────────────────────────────────────────

  @doc "Returns `true` only for internal Anthropic employees (`USER_TYPE=ant`)."
  @spec enabled?() :: boolean()
  def enabled?, do: System.get_env("USER_TYPE") == "ant"

  @doc "Hidden from help output at all times (internal-only command)."
  @spec hidden?() :: boolean()
  def hidden?, do: true
end
