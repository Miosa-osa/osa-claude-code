defmodule ClaudeCode.Commands.Btw do
  @moduledoc """
  BTW ("by the way") — ask a quick side question without interrupting the
  main conversation.

  Ported from:
    src/commands/btw/index.ts   (metadata + lazy loader)
    src/commands/btw/btw.tsx    (interactive React component)

  ## Behaviour

  `/btw <question>` forks the current message history into a lightweight
  "side question" context, runs a single-turn inference call with the
  question as the user message, streams the response to the terminal, then
  discards the side context — the main conversation is completely unaffected.

  The TypeScript implementation renders an interactive Ink/React component
  (`BtwSideQuestion`) that:

  1. Extracts the compaction-boundary-safe message slice from the current
     conversation via `getMessagesAfterCompactBoundary`.
  2. Derives a forked agent context from `getLastCacheSafeParams` so that
     prompt-cache hits are maximised even for the forked call.
  3. Calls `runSideQuestion(question, context, abortController)` which
     submits the question to the API as a non-streaming tool-less turn.
  4. Renders the markdown response inside a `ScrollBox`, supporting
     `↑`/`↓` scroll navigation and an auto-scroll cursor.
  5. Listens for any keypress (except scroll keys) to dismiss the overlay
     and call `onDone`.

  In the Elixir port the interactive TUI component is replaced by a
  `{:prompt, …}` return that hands the question off to the inference engine
  as a side context.  The calling layer is responsible for displaying the
  response without altering the conversation transcript.

  ## Args

  The remainder of the input after `/btw` is used verbatim as the side
  question.  If no question is provided the command returns an error.

  ## Availability

  * Always enabled (no feature gate in the TypeScript source).
  * Supports non-interactive mode: `false` (requires a live terminal).
  * Argument hint: `<question>`
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/btw"

  @impl true
  def description, do: "Ask a quick side question without interrupting the main conversation"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    question =
      case args do
        nil -> ""
        str -> String.trim(str)
      end

    if question == "" do
      {:ok, "Usage: /btw <question>\n\nAsk a quick side question without interrupting the main conversation."}
    else
      run_side_question(question, context)
    end
  end

  # ── Availability metadata ─────────────────────────────────────────────────

  @doc "Always enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: true

  @doc "Visible in help output."
  @spec hidden?() :: boolean()
  def hidden?, do: false

  @doc "Requires an interactive terminal."
  @spec supports_non_interactive?() :: boolean()
  def supports_non_interactive?, do: false

  @doc "Argument hint shown in help."
  @spec argument_hint() :: String.t()
  def argument_hint, do: "<question>"

  # ── Side-question execution ───────────────────────────────────────────────

  defp run_side_question(question, context) do
    # Build a minimal forked prompt context.  The main conversation messages
    # are provided as background context so the model can answer with full
    # awareness, but the side question is submitted as a fresh user message.
    messages = Map.get(context, :messages, [])

    # Use only the messages after the latest compaction boundary so we don't
    # send the full history (mirrors getMessagesAfterCompactBoundary).
    relevant_messages = messages_after_compact_boundary(messages)

    prompt_content = [%{type: "text", text: question}]

    {:prompt,
     %{
       content: prompt_content,
       context_messages: relevant_messages,
       side_question: true,
       progress_message: "thinking…",
       # Side questions do not alter the conversation transcript.
       ephemeral: true
     }}
  end

  # Extract messages after the last :compact_boundary marker.
  # Mirrors `getMessagesAfterCompactBoundary` from the TypeScript source.
  defp messages_after_compact_boundary(messages) do
    case Enum.find_index(messages, &(Map.get(&1, :type) == :compact_boundary)) do
      nil ->
        messages

      idx ->
        Enum.drop(messages, idx + 1)
    end
  end
end
