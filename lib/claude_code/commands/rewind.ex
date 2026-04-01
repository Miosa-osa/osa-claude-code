defmodule ClaudeCode.Commands.Rewind do
  @moduledoc """
  Rewind command — restores the code and/or conversation to a previous state.

  Ported from: src/commands/rewind/rewind.ts + src/commands/rewind/index.ts

  In the TypeScript source this command opens a `MessageSelector` UI component
  that lets the user pick a past turn. Once a turn is selected the REPL
  discards all messages after that point and optionally reverts file-system
  changes tracked in the session's file-history snapshots.

  In this Elixir port the command signals its intent to the calling layer via
  the `{:open_message_selector, context}` tuple. The TUI / host application is
  responsible for rendering a selector and calling back into the session with
  the chosen message index.

  If the host context provides a `:message_selector_fn` callable, it is
  invoked synchronously; otherwise the command returns the
  `:open_message_selector` signal so a higher layer can act on it.

  ## Checkpoint alias

  The `/checkpoint` alias (listed in the TS source) is preserved.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/rewind"

  @impl true
  def description, do: "Restore the code and/or conversation to a previous point"

  @impl true
  def aliases, do: ["checkpoint"]

  @impl true
  def execute(_args, context) do
    case Map.get(context, :open_message_selector) do
      nil ->
        # No selector callback available — signal the host.
        {:open_message_selector, context}

      selector_fn when is_function(selector_fn) ->
        selector_fn.()
        {:skip, nil}
    end
  end
end
