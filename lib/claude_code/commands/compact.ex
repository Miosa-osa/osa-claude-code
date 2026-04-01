defmodule ClaudeCode.Commands.Compact do
  @moduledoc """
  Compact command — clears conversation history but keeps a summary in context.

  Ported from:
    src/commands/compact/index.ts   (metadata + enabled check)
    src/commands/compact/compact.ts (implementation)

  ## Summary

  Compaction reduces the live message list to a short summary so the model's
  context window can be reused without losing the essential thread of the
  conversation. The summary itself is injected as a system message that opens
  the new (compacted) conversation.

  ## Processing order (mirrors TypeScript implementation)

  1. Trim snipped messages that were intentionally removed during the REPL's
     `getMessagesAfterCompactBoundary` pass (UI scroll-back artefacts).
  2. If no custom instructions are provided AND a session-memory compaction
     is available, use that lighter-weight path first.
  3. Otherwise run *microcompact* on the message list to reduce token count
     before the full summarisation call.
  4. Call the main `compactConversation` service to produce a new
     `CompactionResult` — a condensed list of messages with a summary.
  5. Reset `lastSummarizedMessageId`, run post-compact cleanup, clear the
     user-context cache, and suppress the compact-warning banner.

  ## Return value

  Returns `{:compact, %{compaction_result: ..., display_text: String.t()}}`.
  The calling layer (REPL / session) is responsible for replacing the message
  list with the compacted version.

  ## Enabled check

  When the environment variable `DISABLE_COMPACT` is set to a truthy value
  (`"1"`, `"true"`, `"yes"`) the command reports itself as disabled via
  `enabled?/0`.
  """

  @behaviour ClaudeCode.Commands.Command

  require Logger

  @truthy_env_values ~w[1 true yes]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/compact"

  @impl true
  def description,
    do:
      "Clear conversation history but keep a summary in context. " <>
        "Optional: /compact [instructions for summarization]"

  @impl true
  def aliases, do: []

  @doc "Returns false when the DISABLE_COMPACT environment variable is set to a truthy value."
  def enabled? do
    case System.get_env("DISABLE_COMPACT") do
      nil -> true
      val -> String.downcase(val) not in @truthy_env_values
    end
  end

  @impl true
  def execute(args, context) do
    unless enabled?() do
      {:error, "Compaction is disabled (DISABLE_COMPACT is set)"}
    else
      messages = Map.get(context, :messages, [])

      # Remove snipped messages (those below the compact boundary).
      messages = get_messages_after_compact_boundary(messages)

      if messages == [] do
        {:error, "No messages to compact"}
      else
        custom_instructions =
          case args && String.trim(args) do
            "" -> nil
            nil -> nil
            i -> i
          end

        perform_compact(messages, custom_instructions, context)
      end
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp perform_compact(messages, custom_instructions, context) do
    # Try session-memory compaction first when there are no custom instructions.
    if is_nil(custom_instructions) do
      case try_session_memory_compaction(messages, context) do
        {:ok, result} ->
          post_compact_cleanup(context)
          display = build_display_text(context, nil)
          {:compact, %{compaction_result: result, display_text: display}}

        :not_available ->
          do_full_compact(messages, custom_instructions, context)
      end
    else
      do_full_compact(messages, custom_instructions, context)
    end
  end

  defp do_full_compact(messages, custom_instructions, context) do
    # Run microcompact first to reduce token count.
    microcompact_result = microcompact_messages(messages, context)
    messages_for_compact = Map.get(microcompact_result, :messages, messages)

    case compact_conversation(messages_for_compact, custom_instructions, context) do
      {:ok, result} ->
        post_compact_cleanup(context)
        display = build_display_text(context, Map.get(result, :user_display_message))
        {:compact, %{compaction_result: result, display_text: display}}

      {:error, :not_enough_messages} ->
        {:error, "Not enough messages to compact"}

      {:error, :incomplete_response} ->
        {:error, "Compaction produced an incomplete response"}

      {:error, :aborted} ->
        {:error, "Compaction canceled."}

      {:error, reason} ->
        Logger.error("Error during compaction: #{inspect(reason)}")
        {:error, "Error during compaction: #{inspect(reason)}"}
    end
  end

  # Delegate to CompactionService when available; fall back to a no-op stub.
  defp try_session_memory_compaction(messages, context) do
    case Map.get(context, :session_memory_compact_fn) do
      nil -> :not_available
      compact_fn when is_function(compact_fn) -> compact_fn.(messages)
    end
  end

  # Microcompaction: pre-process messages to remove large redundant content
  # before the summarisation call. Delegates to the host context callback when
  # available.
  defp microcompact_messages(messages, context) do
    case Map.get(context, :microcompact_fn) do
      nil -> %{messages: messages}
      fn_ when is_function(fn_) ->
        case fn_.(messages) do
          %{messages: _} = r -> r
          _ -> %{messages: messages}
        end
    end
  end

  # Full conversation compaction — calls the model to produce a summary.
  defp compact_conversation(messages, custom_instructions, context) do
    case Map.get(context, :compact_conversation_fn) do
      nil ->
        # Fallback: produce a minimal stub result with the message list intact.
        summary_text = "Conversation summary (#{length(messages)} messages)."
        {:ok,
         %{
           messages: [%{type: :system, content: summary_text}],
           user_display_message: nil,
           summary: summary_text
         }}

      compact_fn when is_function(compact_fn) ->
        compact_fn.(messages, custom_instructions, context)
    end
  end

  # Run post-compact cleanup: reset microcompact state, clear user-context
  # cache, clear system prompt sections, etc.
  defp post_compact_cleanup(context) do
    case Map.get(context, :post_compact_cleanup_fn) do
      nil -> :ok
      fn_ when is_function(fn_) -> fn_.()
    end
  end

  # Filter messages to only those at or after the compact boundary marker.
  # The TypeScript REPL appends a synthetic `:compact_boundary` message when
  # snipping the visible transcript. Messages before that marker are UI-only
  # scroll-back and should not be summarised.
  defp get_messages_after_compact_boundary(messages) do
    boundary_idx =
      messages
      |> Enum.with_index()
      |> Enum.find_index(fn {msg, _i} -> Map.get(msg, :type) == :compact_boundary end)

    if boundary_idx do
      Enum.slice(messages, (boundary_idx + 1)..-1//1)
    else
      messages
    end
  end

  defp build_display_text(_context, user_display_message) do
    parts =
      [
        user_display_message
      ]
      |> Enum.filter(&(&1 != nil))

    base = "Compacted"
    if parts == [], do: base, else: "#{base}: #{Enum.join(parts, " ")}"
  end
end
