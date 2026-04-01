defmodule ClaudeCode.Utils.Tokens do
  @moduledoc """
  Token usage calculation and context-window size estimation.

  Ported from: src/utils/tokens.ts

  ## Overview

  Provides helpers to extract token-usage data from API response messages,
  estimate the current context-window size, and detect when the context
  approaches model limits.

  All functions that walk the `messages` list accept a list of message maps
  with the shape produced by `ClaudeCode.Utils.Messages`.

  ## Key Functions

    * `get_token_usage/1` — Extracts `usage` from a single assistant message.
    * `get_token_count_from_usage/1` — Full context size from a usage map.
    * `token_count_from_last_api_response/1` — Token count from the last API turn.
    * `token_count_with_estimation/1` — Canonical function for threshold checks.
    * `get_current_usage/1` — Raw usage struct from the last API turn.
    * `does_most_recent_exceed_200k/1` — Quick 200k threshold check.
    * `get_assistant_message_content_length/1` — Character count of assistant output.
    * `final_context_tokens_from_last_response/1` — Final context window size
      (excluding cache tokens, suitable for task-budget computations).
  """

  # Synthetic model / message constants — mirrors messages.ts
  @synthetic_model "synthetic"
  @synthetic_messages MapSet.new([
    "Interrupted by the user",
    "Interrupted",
    "[Request interrupted by user]",
    "[Request interrupted by user for tool use]"
  ])

  # ---------------------------------------------------------------------------
  # Single-message helpers
  # ---------------------------------------------------------------------------

  @doc """
  Extracts the `:usage` map from a single assistant message.

  Returns `nil` when the message is not a real API response (synthetic
  messages or messages produced by the synthetic model are excluded).
  """
  @spec get_token_usage(map()) :: map() | nil
  def get_token_usage(%{type: "assistant", message: msg}) do
    usage = Map.get(msg, :usage) || Map.get(msg, "usage")
    model = Map.get(msg, :model) || Map.get(msg, "model")
    content = Map.get(msg, :content) || Map.get(msg, "content") || []

    first_text =
      case content do
        [%{type: "text", text: t} | _] -> t
        [%{"type" => "text", "text" => t} | _] -> t
        _ -> nil
      end

    is_synthetic_message = first_text && MapSet.member?(@synthetic_messages, first_text)
    is_synthetic_model = model == @synthetic_model

    if usage && !is_synthetic_message && !is_synthetic_model do
      usage
    else
      nil
    end
  end

  def get_token_usage(_), do: nil

  @doc """
  Calculates the total context-window token count from a usage map.

  Sums input tokens, cache creation tokens, cache read tokens, and output
  tokens.
  """
  @spec get_token_count_from_usage(map()) :: non_neg_integer()
  def get_token_count_from_usage(usage) when is_map(usage) do
    get_int(usage, :input_tokens) +
      get_int(usage, :cache_creation_input_tokens) +
      get_int(usage, :cache_read_input_tokens) +
      get_int(usage, :output_tokens)
  end

  @doc """
  Returns the token count reported by the last API response in `messages`.

  Walks backwards through the list until a real usage-bearing assistant
  message is found.  Returns 0 when no such message exists.
  """
  @spec token_count_from_last_api_response(list()) :: non_neg_integer()
  def token_count_from_last_api_response(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(0, fn msg ->
      case get_token_usage(msg) do
        nil -> nil
        usage -> get_token_count_from_usage(usage)
      end
    end)
  end

  @doc """
  Returns only the `output_tokens` from the last API response.

  **WARNING:** Do NOT use this for threshold comparisons (autocompact,
  session memory).  Use `token_count_with_estimation/1` instead, which
  measures the full context size.  This function only measures how many tokens
  Claude generated in a single response.
  """
  @spec message_token_count_from_last_api_response(list()) :: non_neg_integer()
  def message_token_count_from_last_api_response(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(0, fn msg ->
      case get_token_usage(msg) do
        nil -> nil
        usage -> get_int(usage, :output_tokens)
      end
    end)
  end

  @doc """
  Final context-window token count from the last API response.

  Excludes cache tokens (uses input + output only) to match the server-side
  task-budget formula.  Falls back to `token_count_from_last_api_response`
  when no iterations data is present.
  """
  @spec final_context_tokens_from_last_response(list()) :: non_neg_integer()
  def final_context_tokens_from_last_response(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(0, fn msg ->
      case get_token_usage(msg) do
        nil ->
          nil

        usage ->
          iterations = Map.get(usage, :iterations) || Map.get(usage, "iterations")

          if is_list(iterations) and length(iterations) > 0 do
            last = List.last(iterations)
            get_int(last, :input_tokens) + get_int(last, :output_tokens)
          else
            get_int(usage, :input_tokens) + get_int(usage, :output_tokens)
          end
      end
    end)
  end

  @doc """
  Returns the raw usage map from the last API response, or `nil`.
  """
  @spec get_current_usage(list()) :: map() | nil
  def get_current_usage(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(nil, fn msg -> get_token_usage(msg) end)
  end

  @doc """
  Returns true when the most recent assistant response exceeded 200k tokens.
  """
  @spec does_most_recent_exceed_200k(list()) :: boolean()
  def does_most_recent_exceed_200k(messages) when is_list(messages) do
    threshold = 200_000

    case Enum.find(Enum.reverse(messages), &(&1[:type] == "assistant" || &1["type"] == "assistant")) do
      nil -> false
      msg ->
        case get_token_usage(msg) do
          nil -> false
          usage -> get_token_count_from_usage(usage) > threshold
        end
    end
  end

  @doc """
  Canonical function for measuring context window size when checking thresholds.

  Uses the last API response's full token count (input + cache + output) and
  adds a rough character-based estimate for any messages appended since then.

  This function correctly handles parallel tool calls where multiple assistant
  records share the same API response id.

  Always use this instead of cumulative token counting or
  `token_count_from_last_api_response/1`.
  """
  @spec token_count_with_estimation(list()) :: non_neg_integer()
  def token_count_with_estimation(messages) when is_list(messages) do
    indexed = Enum.with_index(messages)

    result =
      indexed
      |> Enum.reverse()
      |> Enum.find_value(nil, fn {msg, i} ->
        case get_token_usage(msg) do
          nil ->
            nil

          usage ->
            # Walk back to find the first sibling with the same response id
            response_id = get_message_id(msg)
            anchor_index = if response_id, do: find_first_sibling_index(messages, i, response_id), else: i

            tail = Enum.drop(messages, anchor_index + 1)
            estimate = rough_token_estimate(tail)
            {get_token_count_from_usage(usage) + estimate}
        end
      end)

    case result do
      nil -> rough_token_estimate(messages)
      {count} -> count
    end
  end

  @doc """
  Estimates the character content length of an assistant message.

  Counts text, thinking, redacted thinking, and tool-use input.
  Used for spinner token estimation (characters / 4 ≈ tokens).
  """
  @spec get_assistant_message_content_length(map()) :: non_neg_integer()
  def get_assistant_message_content_length(%{type: "assistant", message: msg}) do
    content = Map.get(msg, :content) || Map.get(msg, "content") || []

    Enum.reduce(content, 0, fn block, acc ->
      type = Map.get(block, :type) || Map.get(block, "type")

      case type do
        "text" ->
          text = Map.get(block, :text) || Map.get(block, "text") || ""
          acc + byte_size(text)

        "thinking" ->
          thinking = Map.get(block, :thinking) || Map.get(block, "thinking") || ""
          acc + byte_size(thinking)

        "redacted_thinking" ->
          data = Map.get(block, :data) || Map.get(block, "data") || ""
          acc + byte_size(data)

        "tool_use" ->
          input = Map.get(block, :input) || Map.get(block, "input") || %{}
          acc + byte_size(Jason.encode!(input))

        _ ->
          acc
      end
    end)
  end

  def get_assistant_message_content_length(_), do: 0

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec get_int(map(), atom() | String.t()) :: non_neg_integer()
  defp get_int(map, key) when is_atom(key) do
    v = Map.get(map, key) || Map.get(map, Atom.to_string(key)) || 0
    if is_integer(v), do: max(v, 0), else: 0
  end

  @spec get_message_id(map()) :: String.t() | nil
  defp get_message_id(%{message: msg}) do
    Map.get(msg, :id) || Map.get(msg, "id")
  end

  defp get_message_id(_), do: nil

  # Find the earliest index in messages that shares the same response_id
  @spec find_first_sibling_index(list(), non_neg_integer(), String.t()) :: non_neg_integer()
  defp find_first_sibling_index(messages, current_index, response_id) do
    # Walk backwards from current_index - 1
    current_index..0//-1
    |> Enum.reduce_while(current_index, fn idx, acc ->
      if idx == current_index do
        {:cont, acc}
      else
        msg = Enum.at(messages, idx)
        msg_id = if msg, do: get_message_id(msg), else: nil

        cond do
          msg_id == response_id -> {:cont, idx}
          msg_id != nil -> {:halt, acc}
          true -> {:cont, acc}
        end
      end
    end)
  end

  # Rough token estimate: count characters / 4
  @spec rough_token_estimate(list()) :: non_neg_integer()
  defp rough_token_estimate(messages) when is_list(messages) do
    total_chars =
      Enum.reduce(messages, 0, fn msg, acc ->
        content =
          case msg do
            %{message: %{content: c}} -> c
            %{message: %{"content" => c}} -> c
            %{"message" => %{"content" => c}} -> c
            _ -> []
          end

        content_chars =
          content
          |> List.wrap()
          |> Enum.reduce(0, fn block, bacc ->
            text =
              Map.get(block, :text) ||
                Map.get(block, "text") ||
                inspect(block)

            bacc + byte_size(text)
          end)

        acc + content_chars
      end)

    div(total_chars, 4)
  end
end
