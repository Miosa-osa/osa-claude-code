defmodule ClaudeCode.Utils.Messages do
  @moduledoc """
  Message construction and manipulation utilities.

  Ported from: src/utils/messages.ts (5 512 LOC)

  This module handles:
    - Building typed message structs (user, assistant, tool_result, system)
    - Normalising messages for the Anthropic API wire format
    - Token estimation
    - Content block manipulation (truncation, merging, deduplication)
    - Synthetic / interrupt messages
    - Short stable message ID derivation (base-36 from UUID)

  Message shapes match the Anthropic Messages API:
    %{role: "user",      content: "text" | [content_block]}
    %{role: "assistant", content: [content_block]}

  All content blocks are maps with at least %{type: atom_or_string}.
  """

  # ── Constants (mirror messages.ts) ─────────────────────────────────────

  @interrupt_message "[Request interrupted by user]"
  @interrupt_message_for_tool_use "[Request interrupted by user for tool use]"
  @cancel_message "The user doesn't want to take this action right now. STOP what you are doing and wait for the user to tell you how to proceed."
  @reject_message "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed."
  @reject_message_with_reason_prefix "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). To tell you how to proceed, the user said:\n"
  @no_content_message "\u200b"
  @synthetic_model "<synthetic>"
  @no_response_requested "No response requested."
  @synthetic_tool_result_placeholder "[Tool result missing due to internal error]"

  # Approximate token counts; used for estimation only.
  # Typical GPT/Claude tokeniser: ~4 chars per token for English prose.
  @chars_per_token 4

  def interrupt_message, do: @interrupt_message
  def interrupt_message_for_tool_use, do: @interrupt_message_for_tool_use
  def cancel_message, do: @cancel_message
  def reject_message, do: @reject_message
  def reject_message_with_reason_prefix, do: @reject_message_with_reason_prefix
  def no_content_message, do: @no_content_message
  def no_response_requested, do: @no_response_requested
  def synthetic_tool_result_placeholder, do: @synthetic_tool_result_placeholder
  def synthetic_model, do: @synthetic_model

  # ── Message creation ───────────────────────────────────────────────────

  @doc """
  Build a user message.

  `content` may be a plain string or a list of content block maps.
  Optional keyword options:
    - uuid:       override auto-generated UUID
    - timestamp:  override auto-generated ISO timestamp
    - is_meta:    mark as meta (not displayed in UI)
    - is_virtual: mark as virtual (not sent to API)
    - tool_use_result: attach tool output value
  """
  @spec create_user_message(String.t() | [map()], keyword()) :: map()
  def create_user_message(content, opts \\ []) do
    content = coerce_content(content)

    %{
      type: "user",
      role: "user",
      uuid: Keyword.get(opts, :uuid) || generate_uuid(),
      timestamp: Keyword.get(opts, :timestamp) || utc_now_iso(),
      message: %{
        role: "user",
        content: content
      },
      is_meta: Keyword.get(opts, :is_meta),
      is_virtual: Keyword.get(opts, :is_virtual),
      is_compact_summary: Keyword.get(opts, :is_compact_summary),
      tool_use_result: Keyword.get(opts, :tool_use_result),
      source_tool_assistant_uuid: Keyword.get(opts, :source_tool_assistant_uuid),
      permission_mode: Keyword.get(opts, :permission_mode),
      origin: Keyword.get(opts, :origin)
    }
  end

  @doc """
  Build a synthetic assistant message from string or content blocks.
  """
  @spec create_assistant_message(String.t() | [map()], keyword()) :: map()
  def create_assistant_message(content, opts \\ []) do
    blocks =
      case content do
        text when is_binary(text) ->
          [%{type: "text", text: if(text == "", do: @no_content_message, else: text)}]

        blocks when is_list(blocks) ->
          blocks
      end

    usage = Keyword.get(opts, :usage) || empty_usage()

    %{
      type: "assistant",
      uuid: Keyword.get(opts, :uuid) || generate_uuid(),
      timestamp: Keyword.get(opts, :timestamp) || utc_now_iso(),
      message: %{
        id: generate_uuid(),
        type: "message",
        role: "assistant",
        model: @synthetic_model,
        content: blocks,
        stop_reason: "stop_sequence",
        stop_sequence: "",
        usage: usage
      },
      is_api_error_message: Keyword.get(opts, :is_api_error_message, false),
      is_virtual: Keyword.get(opts, :is_virtual),
      request_id: Keyword.get(opts, :request_id)
    }
  end

  @doc """
  Build a system message.
  """
  @spec create_system_message(String.t(), keyword()) :: map()
  def create_system_message(text, opts \\ []) do
    %{
      type: "system",
      subtype: Keyword.get(opts, :subtype, "informational"),
      uuid: generate_uuid(),
      timestamp: utc_now_iso(),
      content: text,
      level: Keyword.get(opts, :level, "info")
    }
  end

  @doc """
  Build a tool_result content block (not a full message — this is the
  content block embedded inside a user message).

  Returns a map suitable for wrapping with `create_user_message/2`.
  """
  @spec create_tool_result(String.t(), String.t() | [map()], keyword()) :: map()
  def create_tool_result(tool_use_id, content, opts \\ []) do
    %{
      type: "tool_result",
      tool_use_id: tool_use_id,
      content: content,
      is_error: Keyword.get(opts, :is_error, false)
    }
  end

  @doc """
  Wrap a tool_result block inside a user message, linking it to the
  assistant message that contained the matching tool_use block.
  """
  @spec create_tool_result_message(String.t(), String.t() | [map()], String.t(), keyword()) ::
          map()
  def create_tool_result_message(tool_use_id, content, source_assistant_uuid, opts \\ []) do
    block = create_tool_result(tool_use_id, content, opts)

    create_user_message([block],
      source_tool_assistant_uuid: source_assistant_uuid
    )
  end

  @doc """
  Produce the canonical user interruption message.
  """
  @spec create_user_interruption_message(boolean()) :: map()
  def create_user_interruption_message(tool_use \\ false) do
    text = if tool_use, do: @interrupt_message_for_tool_use, else: @interrupt_message
    create_user_message([%{type: "text", text: text}])
  end

  @doc """
  A tool_result block whose content signals the current operation was
  cancelled. Used to stop an in-progress tool call cleanly.
  """
  @spec create_tool_result_stop_message(String.t()) :: map()
  def create_tool_result_stop_message(tool_use_id) do
    %{
      type: "tool_result",
      content: @cancel_message,
      is_error: true,
      tool_use_id: tool_use_id
    }
  end

  # ── Normalisation for API ──────────────────────────────────────────────

  @doc """
  Convert the internal message list to the wire format expected by the
  Anthropic Messages API.

  Rules (mirror normalizeMessages in messages.ts):
    - Drop progress, attachment, and system messages (API-invisible)
    - Ensure string `content` is wrapped as a text block list
    - Strip internal-only fields (uuid, timestamp, is_meta, etc.)
    - Merge consecutive messages with the same role where possible
    - Drop messages where all content blocks are empty
  """
  @spec normalize_messages_for_api([map()]) :: [map()]
  def normalize_messages_for_api(messages) do
    messages
    |> Enum.filter(&api_visible?/1)
    |> Enum.map(&to_api_message/1)
    |> Enum.reject(&empty_message?/1)
    |> merge_consecutive_same_role()
  end

  @doc """
  Like `normalize_messages_for_api/1` but also returns one normalised
  message per content block (useful for rendering / UI).
  """
  @spec normalize_messages([map()]) :: [map()]
  def normalize_messages(messages) do
    Enum.flat_map(messages, fn msg ->
      case msg[:type] do
        t when t in ["assistant", "user"] ->
          content = get_in(msg, [:message, :content]) || msg[:content] || []

          blocks =
            if is_binary(content),
              do: [%{type: "text", text: content}],
              else: content

          Enum.map(blocks, fn block ->
            Map.merge(msg, %{message: %{role: msg_role(msg), content: [block]}})
          end)

        _ ->
          [msg]
      end
    end)
  end

  # ── Token estimation ───────────────────────────────────────────────────

  @doc """
  Estimate the token count for a list of messages.

  Uses a character-to-token ratio heuristic (4 chars ≈ 1 token). This is a
  fast approximation; the real count comes from the API `usage` field.
  """
  @spec count_tokens([map()]) :: non_neg_integer()
  def count_tokens(messages) when is_list(messages) do
    messages
    |> Enum.map(&count_tokens_in_message/1)
    |> Enum.sum()
  end

  defp count_tokens_in_message(msg) do
    content = msg_content(msg)
    text = content_to_text(content)
    div(String.length(text), @chars_per_token)
  end

  defp content_to_text(content) when is_binary(content), do: content

  defp content_to_text(content) when is_list(content) do
    Enum.map_join(content, "", fn block ->
      cond do
        block[:text] -> block[:text]
        block[:thinking] -> block[:thinking]
        is_binary(block[:content]) -> block[:content]
        is_list(block[:content]) -> content_to_text(block[:content])
        true -> ""
      end
    end)
  end

  defp content_to_text(_), do: ""

  # ── Content truncation ─────────────────────────────────────────────────

  @doc """
  Truncate message content so the estimated token count is at or below
  `token_limit`. Returns the (possibly shortened) message list.

  Truncation strategy:
    1. If total already fits, return as-is.
    2. Remove the oldest messages from the start (keep system + recent context).
    3. If still over, truncate text content of the earliest remaining message.
  """
  @spec truncate_content([map()], pos_integer()) :: [map()]
  def truncate_content(messages, token_limit) do
    if count_tokens(messages) <= token_limit do
      messages
    else
      messages
      |> drop_oldest_until_fits(token_limit)
      |> truncate_first_message_text(token_limit)
    end
  end

  defp drop_oldest_until_fits(messages, limit) do
    # Keep at least the system messages at the front plus a minimum context window.
    {system_msgs, rest} = Enum.split_while(messages, &(&1[:type] == "system"))

    do_drop(system_msgs, rest, limit)
  end

  defp do_drop(system_msgs, [], _limit), do: system_msgs

  defp do_drop(system_msgs, rest, limit) do
    all = system_msgs ++ rest

    if count_tokens(all) <= limit do
      all
    else
      # Drop the oldest non-system message
      case rest do
        [] -> system_msgs
        [_ | tail] -> do_drop(system_msgs, tail, limit)
      end
    end
  end

  defp truncate_first_message_text(messages, limit) do
    case messages do
      [] ->
        []

      [first | rest] ->
        budget = limit - count_tokens(rest)
        target_chars = max(budget * @chars_per_token, 0)
        [truncate_message_text(first, target_chars) | rest]
    end
  end

  defp truncate_message_text(msg, max_chars) do
    content = msg_content(msg)

    truncated =
      case content do
        text when is_binary(text) ->
          String.slice(text, 0, max_chars)

        blocks when is_list(blocks) ->
          Enum.map(blocks, fn block ->
            if block[:type] == "text" && is_binary(block[:text]) do
              %{block | text: String.slice(block[:text], 0, max_chars)}
            else
              block
            end
          end)

        other ->
          other
      end

    put_msg_content(msg, truncated)
  end

  # ── Short ID derivation ────────────────────────────────────────────────

  @doc """
  Derive a short stable 6-char base-36 ID from a UUID string.

  Mirrors `deriveShortMessageId` in messages.ts: take the first 10 hex
  chars of the UUID (dashes stripped), parse as integer, format as base-36,
  take the first 6 characters.
  """
  @spec derive_short_message_id(String.t()) :: String.t()
  def derive_short_message_id(uuid) when is_binary(uuid) do
    hex = String.replace(uuid, "-", "") |> String.slice(0, 10)

    case Integer.parse(hex, 16) do
      {n, _} ->
        Integer.to_string(n, 36)
        |> String.downcase()
        |> String.slice(0, 6)
        |> String.pad_trailing(6, "0")

      :error ->
        "000000"
    end
  end

  # ── Synthetic message detection ────────────────────────────────────────

  @doc """
  Return true if this message contains one of the fixed synthetic content
  strings (interrupt, cancel, etc.).
  """
  @spec synthetic_message?(map()) :: boolean()
  def synthetic_message?(msg) do
    synthetic_texts = MapSet.new([
      @interrupt_message,
      @interrupt_message_for_tool_use,
      @cancel_message,
      @reject_message,
      @no_response_requested
    ])

    content = msg_content(msg)

    case content do
      [%{type: "text", text: text}] -> MapSet.member?(synthetic_texts, text)
      text when is_binary(text) -> MapSet.member?(synthetic_texts, text)
      _ -> false
    end
  end

  # ── Message merging / deduplication ───────────────────────────────────

  @doc """
  Deduplicate messages by UUID. Last occurrence wins (matches append-only
  JSONL semantics where a re-persisted message replaces an earlier one).
  """
  @spec deduplicate_messages([map()]) :: [map()]
  def deduplicate_messages(messages) do
    # Accumulate in reverse order (prepend) for O(1) append; reverse at the end.
    # In-place UUID replacement iterates the already-accumulated reversed list, which is fine.
    {reversed, _seen} =
      Enum.reduce(messages, {[], MapSet.new()}, fn msg, {acc, seen} ->
        uuid = msg[:uuid]

        if uuid && MapSet.member?(seen, uuid) do
          # Replace the earlier occurrence (acc is reversed, order doesn't affect correctness here)
          {Enum.map(acc, fn m -> if m[:uuid] == uuid, do: msg, else: m end), seen}
        else
          {[msg | acc], if(uuid, do: MapSet.put(seen, uuid), else: seen)}
        end
      end)

    Enum.reverse(reversed)
  end

  @doc """
  Merge a list of tool_result content blocks that belong to the same
  assistant message turn into a single user message.

  Consecutive tool_result blocks with the same tool_use_id are preserved
  as separate entries; duplicate tool_use_ids get the last value.
  """
  @spec merge_tool_results([map()]) :: [map()]
  def merge_tool_results(messages) do
    # Accumulate in reverse; merge with the head of the reversed list (= last appended element).
    reversed =
      Enum.reduce(messages, [], fn msg, acc ->
        content = msg_content(msg)

        cond do
          is_list(content) && Enum.all?(content, &(&1[:type] == "tool_result")) &&
              acc != [] &&
              is_list(msg_content(hd(acc))) &&
              Enum.all?(msg_content(hd(acc)), &(&1[:type] == "tool_result")) ->
            # Merge tool_result blocks into the last accumulated message (head of reversed list)
            prev = hd(acc)
            merged_content = msg_content(prev) ++ content
            [put_msg_content(prev, merged_content) | tl(acc)]

          true ->
            [msg | acc]
        end
      end)

    Enum.reverse(reversed)
  end

  # ── XML tag extraction ─────────────────────────────────────────────────

  @doc """
  Extract the text content of the first occurrence of an XML-like tag in
  `html`. Returns `nil` when not found.

  Mirrors `extractTag` in messages.ts. Handles nested tags of the same
  type and multi-line content. Tags may have attributes.

  Examples:
      iex> extract_tag("<foo>bar</foo>", "foo")
      "bar"
      iex> extract_tag("<foo attr='x'>bar</foo>", "foo")
      "bar"
      iex> extract_tag("no tags here", "foo")
      nil
  """
  @spec extract_tag(String.t(), String.t()) :: String.t() | nil
  def extract_tag(html, tag_name) when is_binary(html) and is_binary(tag_name) do
    if String.trim(html) == "" || String.trim(tag_name) == "" do
      nil
    else
      escaped = Regex.escape(tag_name)
      pattern = ~r/<#{escaped}(?:\s[^>]*)?>[\s\S]*?<\/#{escaped}>/i

      case Regex.run(pattern, html, return: :index) do
        nil ->
          nil

        [{start, len}] ->
          full_match = String.slice(html, start, len)
          opening_pattern = ~r/^<#{escaped}(?:\s[^>]*)?>(.*)$/si
          closing_tag = "</#{tag_name}>"

          case Regex.run(opening_pattern, full_match, capture: :all_but_first) do
            [after_open] ->
              # Strip closing tag from the end
              String.replace_suffix(after_open, closing_tag, "")
              |> (fn s ->
                    # Handle case-insensitive closing tag
                    String.replace_suffix(
                      s,
                      "</#{String.upcase(tag_name)}>",
                      ""
                    )
                  end).()

            _ ->
              nil
          end
      end
    end
  end

  # ── Empty usage helper ─────────────────────────────────────────────────

  @doc """
  Return a zeroed usage map compatible with the Anthropic API response shape.
  """
  @spec empty_usage() :: map()
  def empty_usage do
    %{
      input_tokens: 0,
      output_tokens: 0,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 0
    }
  end

  # ── Private helpers ────────────────────────────────────────────────────

  # Returns true for message types that the API processes.
  defp api_visible?(%{type: t}) when t in ["user", "assistant"], do: true
  defp api_visible?(_), do: false

  # Convert internal message representation to API wire format.
  defp to_api_message(msg) do
    role = msg_role(msg)
    content = msg_content(msg)

    # Normalise string content to a list of text blocks
    api_content =
      case content do
        text when is_binary(text) -> [%{type: "text", text: text}]
        blocks when is_list(blocks) -> Enum.map(blocks, &normalize_block/1)
        _ -> []
      end

    # Strip API-invisible blocks (connectors, advisors, etc.)
    api_content = Enum.reject(api_content, &internal_only_block?/1)

    %{role: role, content: api_content}
  end

  defp normalize_block(%{type: t} = block) when is_atom(t),
    do: Map.put(block, :type, Atom.to_string(t))

  defp normalize_block(block), do: block

  # Blocks that must never be sent to the Anthropic API
  defp internal_only_block?(%{type: t}) when t in ["connector_text", "advisor_tool_result"],
    do: true

  defp internal_only_block?(_), do: false

  defp empty_message?(%{content: []}), do: true

  defp empty_message?(%{content: content}) when is_list(content) do
    Enum.all?(content, fn
      %{type: "text", text: ""} -> true
      %{type: "text", text: text} -> String.trim(text) == ""
      _ -> false
    end)
  end

  defp empty_message?(_), do: false

  # Merge consecutive same-role messages by concatenating their content
  # blocks. The API rejects conversations where two adjacent messages share
  # the same role.
  defp merge_consecutive_same_role([]), do: []

  defp merge_consecutive_same_role([single]), do: [single]

  defp merge_consecutive_same_role([first | rest]) do
    {merged, remaining} =
      Enum.reduce(rest, {first, []}, fn msg, {current, acc} ->
        if msg[:role] == current[:role] do
          # Merge into current
          merged_content = List.wrap(current[:content]) ++ List.wrap(msg[:content])
          {Map.put(current, :content, merged_content), acc}
        else
          # Role change — push current and start fresh
          {msg, [current | acc]}
        end
      end)

    Enum.reverse([merged | remaining])
  end

  defp msg_role(%{role: role}), do: role
  defp msg_role(%{type: "user"}), do: "user"
  defp msg_role(%{type: "assistant"}), do: "assistant"
  defp msg_role(%{message: %{role: role}}), do: role
  defp msg_role(_), do: "user"

  defp msg_content(%{message: %{content: content}}), do: content
  defp msg_content(%{content: content}), do: content
  defp msg_content(_), do: []

  defp put_msg_content(%{message: _} = msg, content),
    do: put_in(msg, [:message, :content], content)

  defp put_msg_content(msg, content), do: Map.put(msg, :content, content)

  defp coerce_content(text) when is_binary(text) do
    if text == "", do: @no_content_message, else: text
  end

  defp coerce_content(blocks) when is_list(blocks), do: blocks

  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> format_uuid()
  end

  defp format_uuid(<<a::32, b::16, _::4, c::12, _::2, d::6, e::8, f::48>>) do
    hex = fn n, pad ->
      Integer.to_string(n, 16)
      |> String.pad_leading(pad, "0")
      |> String.downcase()
    end

    "#{hex.(a, 8)}-#{hex.(b, 4)}-4#{hex.(c, 3)}-#{hex.(Bitwise.bor(d, 0b10), 2)}#{hex.(e, 2)}-#{hex.(f, 12)}"
  end

  defp utc_now_iso do
    DateTime.utc_now() |> DateTime.to_iso8601()
  end
end
