defmodule ClaudeCode.Commands.Bughunter do
  @moduledoc """
  Bug hunter mode command — disabled stub.

  Ported from: src/commands/bughunter/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  The bughunter command was designed to activate a specialised "bug hunter"
  mode that directs the model to proactively search for latent bugs in the
  current codebase — not just respond to user queries.  When active, the
  model would:

  1. Scan recently modified files (via `git diff` / `git log`) to identify
     areas of churn and risk.
  2. Prioritise investigation of files that lack test coverage.
  3. For each suspicious code path, construct a hypothesis, write a minimal
     reproduction, and report findings in a structured format.

  The feature was not completed before the public source snapshot was taken,
  so the command ships as a disabled stub.  The slot is retained here so the
  name is reserved and the module can be re-enabled without registry changes.

  ## Re-enabling

  Set the environment variable `BUGHUNTER_ENABLED=1` (or `true`) to make the
  command visible in help output and callable.  The `execute/2` callback will
  need a concrete implementation before it is useful.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/bughunter"

  @impl true
  def description, do: "Activate bug hunter mode to proactively search for latent bugs"

  @impl true
  def aliases, do: []

  @impl true
  def execute(_args, _context) do
    {:error, "The bughunter command is disabled."}
  end

  # ── Availability ─────────────────────────────────────────────────────────

  @doc "Returns `true` only when the `BUGHUNTER_ENABLED` environment variable is set."
  @spec enabled?() :: boolean()
  def enabled?, do: System.get_env("BUGHUNTER_ENABLED") in ["1", "true", "yes"]

  @doc "Hidden from help output unless explicitly enabled."
  @spec hidden?() :: boolean()
  def hidden?, do: not enabled?()
end
