defmodule ClaudeCode.Commands.BackfillSessions do
  @moduledoc """
  Backfill session data command — disabled stub.

  Ported from: src/commands/backfill-sessions/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  The backfill-sessions command was an internal maintenance utility for
  retroactively populating session metadata (titles, tags, summaries) for
  sessions that pre-dated the introduction of automatic metadata extraction.
  The feature was completed and the command disabled once all production
  session records had been backfilled.

  ## Behaviour when re-enabled

  When active the command was expected to:

  1. Enumerate all session JSONL files under the session storage directory.
  2. For each session that lacks a title or summary, replay its message
     transcript through a lightweight summarisation pass.
  3. Persist the generated metadata back to the session record.
  4. Return a summary of how many sessions were updated vs already complete.

  The command was gated on `USER_TYPE=ant` so it was only available to
  internal Anthropic employees.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/backfill-sessions"

  @impl true
  def description, do: "Backfill metadata for historical sessions (ant-only)"

  @impl true
  def aliases, do: []

  @impl true
  def execute(_args, _context) do
    {:error, "The backfill-sessions command is disabled."}
  end

  # ── Availability ─────────────────────────────────────────────────────────

  @doc "Returns `true` only for internal Anthropic employees (`USER_TYPE=ant`)."
  @spec enabled?() :: boolean()
  def enabled?, do: System.get_env("USER_TYPE") == "ant"

  @doc "Hidden from help output at all times."
  @spec hidden?() :: boolean()
  def hidden?, do: true
end
