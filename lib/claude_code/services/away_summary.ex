defmodule ClaudeCode.Services.AwaySummary do
  @moduledoc """
  Generates a short "while you were away" session recap.

  Produces 1-3 sentences describing the high-level task and concrete next
  step when the user returns to an active session. Sources recent messages
  (up to the last 30) and optional session-memory content to build context.

  Returns `nil` on abort, empty transcript, or API error — callers should
  treat `nil` as "no recap available" and show a generic message.

  Ported from: src/services/awaySummary.ts
  """

  require Logger

  # Recap only needs recent context — truncate to avoid "prompt too long" on
  # large sessions. 30 messages ≈ ~15 exchanges, plenty for "where we left off."
  @recent_message_window 30

  # ── Types ─────────────────────────────────────────────────────────────────

  @type message :: map()

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Generate a short session recap for the "while you were away" card.

  `messages` is the full conversation history. The function truncates to
  the most recent `#{@recent_message_window}` messages internally.

  Returns `{:ok, summary_text}` on success or `{:ok, nil}` when:
  - `messages` is empty
  - the API call was aborted
  - the model returned an error response
  - any exception is raised during generation
  """
  @spec generate(messages :: [message()]) :: {:ok, String.t() | nil}
  def generate([]), do: {:ok, nil}

  def generate(messages) when is_list(messages) do
    try do
      memory = get_session_memory_content()
      recent = Enum.take(messages, -@recent_message_window)
      prompt = build_away_summary_prompt(memory)

      case query_model(recent, prompt) do
        {:ok, text} when is_binary(text) and text != "" ->
          {:ok, text}

        {:ok, _} ->
          {:ok, nil}

        {:error, :aborted} ->
          {:ok, nil}

        {:error, reason} ->
          Logger.debug("[AwaySummary] generation failed: #{inspect(reason)}")
          {:ok, nil}
      end
    rescue
      e ->
        Logger.debug("[AwaySummary] generation raised: #{Exception.message(e)}")
        {:ok, nil}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp build_away_summary_prompt(memory) do
    memory_block =
      if memory && String.trim(memory) != "" do
        "Session memory (broader context):\n#{memory}\n\n"
      else
        ""
      end

    "#{memory_block}The user stepped away and is coming back. Write exactly 1-3 short sentences. " <>
      "Start by stating the high-level task — what they are building or debugging, not implementation details. " <>
      "Next: the concrete next step. Skip status reports and commit recaps."
  end

  defp get_session_memory_content do
    case Application.get_env(:claude_code, :get_session_memory_fn) do
      f when is_function(f, 0) ->
        try do
          f.()
        rescue
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp query_model(recent_messages, prompt) do
    query_fn = Application.get_env(:claude_code, :away_summary_query_fn)

    if is_function(query_fn, 2) do
      query_fn.(recent_messages, prompt)
    else
      # Default: use the configured small-fast model client
      do_query_model(recent_messages, prompt)
    end
  end

  defp do_query_model(recent_messages, prompt) do
    case Application.get_env(:claude_code, :anthropic_client_fn) do
      f when is_function(f, 0) ->
        try do
          client = f.()
          model = Application.get_env(:claude_code, :small_fast_model, "claude-haiku-4-5")

          messages =
            recent_messages ++
              [%{role: "user", content: prompt}]

          case client.messages_create(%{
                 model: model,
                 max_tokens: 256,
                 system: "",
                 messages: messages
               }) do
            {:ok, %{content: content, stop_reason: stop_reason}}
            when stop_reason != "error" ->
              text =
                content
                |> Enum.filter(&(&1["type"] == "text"))
                |> Enum.map(& &1["text"])
                |> Enum.join("")
                |> String.trim()

              {:ok, if(text == "", do: nil, else: text)}

            {:ok, _} ->
              {:ok, nil}

            {:error, reason} ->
              {:error, reason}
          end
        rescue
          e -> {:error, Exception.message(e)}
        end

      _ ->
        Logger.debug("[AwaySummary] No API client configured")
        {:ok, nil}
    end
  end
end
