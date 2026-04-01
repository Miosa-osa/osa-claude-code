defmodule ClaudeCode.Commands.BreakCache do
  @moduledoc """
  Break prompt cache command — disabled stub.

  Ported from: src/commands/break-cache/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  The break-cache command was a developer / internal tool for intentionally
  invalidating the Anthropic prompt cache associated with the current session.
  Prompt caching can cause stale system-prompt content to be served to the
  model; breaking the cache forces a fresh prompt evaluation on the next turn.

  The typical workflow was:

    1. Developer modifies a system-prompt file or tool definition.
    2. Runs `/break-cache` to ensure the new content is not shadowed by a
       cached prompt slot.
    3. Sends a message — the next API call includes a cache-bust signal.

  ## Behaviour when re-enabled

  When active the command was expected to:

  1. Locate the `cache_break` (or equivalent) field in the current session's
     request parameters.
  2. Append a unique nonce string to the system prompt (or set a dedicated
     cache-bust header) so the next API call misses all cached prompt slots.
  3. Update `app_state` to record that a cache break was requested.
  4. Return `{:ok, "Prompt cache broken — next request will re-evaluate the system prompt."}`.

  The command was gated on `USER_TYPE=ant` and was not visible to regular
  users.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/break-cache"

  @impl true
  def description, do: "Break the prompt cache for the current session (ant-only)"

  @impl true
  def aliases, do: []

  @impl true
  def execute(_args, _context) do
    {:error, "The break-cache command is disabled."}
  end

  # ── Availability ─────────────────────────────────────────────────────────

  @doc "Returns `true` only for internal Anthropic employees (`USER_TYPE=ant`)."
  @spec enabled?() :: boolean()
  def enabled?, do: System.get_env("USER_TYPE") == "ant"

  @doc "Hidden from help output at all times."
  @spec hidden?() :: boolean()
  def hidden?, do: true
end
