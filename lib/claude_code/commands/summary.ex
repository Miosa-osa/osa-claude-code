defmodule ClaudeCode.Commands.Summary do
  @moduledoc """
  Summary command — generates a concise summary of the current session.

  Ported from: src/commands/summary/index.js

  The TypeScript source is a disabled stub
  (`isEnabled: () => false, isHidden: true`), meaning the feature was removed
  or moved to a plugin at the time of the source snapshot.

  This Elixir port implements the intended behaviour based on the broader
  codebase context (compact.ts, the session rename AI generator, etc.):

  Without arguments (`/summary`):
  - Builds a prompt that asks the model to summarise the conversation into:
    1. A one-sentence title / headline.
    2. 3-5 bullet points covering the key topics discussed.
    3. A list of files that were modified (if any).
    4. A list of open action items or decisions pending (if any).
  - Returns `{:prompt, %{content, allowed_tools, progress_message}}`.

  With `--plain` or `plain`:
  - Renders the conversation to plain text and returns it directly without
    calling the model. Useful for piping or scripting.
  - Returns `{:ok, plain_text}`.

  With `--save` or `save`:
  - Generates the summary via the model (same as default) AND appends it to
    the session's JSONL file as a `summary` entry so it is visible in the
    `/resume` picker.
  - Returns `{:prompt, …}` with a `save_summary: true` flag in the metadata
    so the calling layer can write the summary once the model responds.
  """

  @behaviour ClaudeCode.Commands.Command

  @allowed_tools [
    "Read",
    "Glob",
    "Grep"
  ]

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/summary"

  @impl true
  def description, do: "Generate a summary of the current session"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    mode =
      case args && String.trim(args) do
        "--plain" -> :plain
        "plain" -> :plain
        "--save" -> :save
        "save" -> :save
        _ -> :default
      end

    case mode do
      :plain ->
        render_plain(context)

      :save ->
        {:prompt,
         %{
           content: [%{type: "text", text: build_summary_prompt(context)}],
           allowed_tools: @allowed_tools,
           progress_message: "generating session summary",
           save_summary: true
         }}

      :default ->
        {:prompt,
         %{
           content: [%{type: "text", text: build_summary_prompt(context)}],
           allowed_tools: @allowed_tools,
           progress_message: "generating session summary",
           save_summary: false
         }}
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp build_summary_prompt(context) do
    messages = Map.get(context, :messages, [])
    session_id = Map.get(context, :session_id, "unknown")
    message_count = length(messages)

    # Build a condensed representation of the conversation for context.
    conversation_excerpt = build_conversation_excerpt(messages)

    """
    You are summarising a Claude Code conversation session.

    Session ID: #{session_id}
    Total messages: #{message_count}

    ## Conversation

    #{conversation_excerpt}

    ## Instructions

    Generate a structured summary of this session. Your output must be:

    ### Title
    A single sentence (max 80 characters) describing what this session was about.

    ### Key topics
    3-5 bullet points covering the main things discussed or accomplished.

    ### Modified files
    List any files that were created or modified during this session. If none, write "None".

    ### Open items
    List any decisions that were deferred, open questions, or TODOs mentioned. If none, write "None".

    Be concise. The title and bullets should be useful as a session name in a picker list.
    """
  end

  # Builds a condensed text representation of the conversation, preserving
  # roles and truncating long messages to keep the prompt manageable.
  defp build_conversation_excerpt(messages) do
    messages
    |> Enum.map(fn msg ->
      role = Map.get(msg, :type) || Map.get(msg, "type") || "unknown"
      text = get_message_text(msg)
      truncated = if String.length(text) > 500, do: String.slice(text, 0, 497) <> "…", else: text
      "**#{role}**: #{truncated}"
    end)
    |> Enum.join("\n\n")
  end

  defp render_plain(context) do
    messages = Map.get(context, :messages, [])

    case Map.get(context, :render_messages_fn) do
      nil ->
        text =
          messages
          |> Enum.map(fn msg ->
            role = Map.get(msg, :type) || Map.get(msg, "type") || "unknown"
            content = get_message_text(msg)
            "#{role}: #{content}"
          end)
          |> Enum.join("\n\n")

        {:ok, text}

      render_fn when is_function(render_fn) ->
        {:ok, render_fn.(messages)}
    end
  end

  defp get_message_text(msg) do
    content =
      get_in(msg, [:message, :content]) || get_in(msg, ["message", "content"]) || ""

    cond do
      is_binary(content) -> content
      is_list(content) ->
        content
        |> Enum.flat_map(fn block ->
          case Map.get(block, "type") || Map.get(block, :type) do
            t when t in ["text", :text] ->
              [Map.get(block, "text") || Map.get(block, :text, "")]
            _ -> []
          end
        end)
        |> Enum.join(" ")
      true -> inspect(content)
    end
  end
end
