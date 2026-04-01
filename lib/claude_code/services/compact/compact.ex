defmodule ClaudeCode.Services.Compact do
  @moduledoc """
  Context compaction — summarise the conversation to free context-window space.

  Ported from:
    src/services/compact/compact.ts     — core compaction logic
    src/services/compact/autoCompact.ts — auto-compact threshold and trigger

  ## How compaction works

  Compaction sends the current conversation to Claude with a structured
  "summarise this conversation" prompt.  The resulting summary becomes the new
  conversation history: a compact-boundary marker followed by one or more
  summary messages that replace all prior messages.

  The TS source distinguishes three compaction modes:

  1. **Full compact** (`compact_conversation/3`) — summarise the entire
     conversation.  All messages before the boundary are replaced by the
     summary.

  2. **Partial compact** (`partial_compact_conversation/4`) — summarise
     only a slice of the conversation (either from an index onward, or up to an
     index).  Messages outside the summarised slice are preserved verbatim.

  3. **Auto-compact** (`auto_compact_if_needed/3`) — triggered automatically
     when token usage crosses the compaction threshold.  Calls full compact
     internally.

  ## Post-compact result layout

      boundary_marker   ← synthetic :system message marking the compaction event
      summary_messages  ← one :user message with the formatted summary
      messages_to_keep  ← verbatim preserved tail (partial compact only)
      attachments       ← file/plan/skill re-injections
      hook_results      ← messages produced by SessionStart hooks

  ## Prompt-too-long retry (CC-1180)

  When the compaction API call itself hits a prompt-too-long error (the
  conversation is so large that even the summarise request is rejected), the
  oldest API-round groups are dropped from the summarisation input and the
  request is retried.  Up to `@max_ptl_retries` retries are attempted.

  ## Token budget integration

  `TokenBudget.should_compact?/2` determines when auto-compact fires.
  See `ClaudeCode.Utils.TokenBudget` for threshold constants.
  """

  require Logger

  alias ClaudeCode.Services.Compact.Prompt
  alias ClaudeCode.Utils.TokenBudget

  # ── Constants ────────────────────────────────────────────────────────────────

  # Maximum tokens the compaction summary output may consume.
  # Based on p99.99 of observed compact summary output = 17,387 tokens.
  @compact_max_output_tokens 20_000

  # Maximum number of files re-injected as attachments after compaction.
  # Post-compact file re-injection constants — used when the file-attachment
  # restore path (createPostCompactFileAttachments) is wired in.
  # Commented out until that path is implemented to avoid unused-attribute warnings.
  # @post_compact_max_files 5
  # @post_compact_token_budget 50_000
  # @post_compact_max_tokens_per_file 5_000

  # Maximum PTL retries before giving up.
  @max_ptl_retries 3

  # PTL retry marker inserted at the head of the truncated message list.
  @ptl_retry_marker "[earlier conversation truncated for compaction retry]"

  # Maximum consecutive auto-compact failures before circuit-breaker trips.
  @max_consecutive_failures 3

  # ── Types ────────────────────────────────────────────────────────────────────

  @type message :: map()

  @type compaction_result :: %{
          boundary_marker: message(),
          summary_messages: [message()],
          messages_to_keep: [message()] | nil,
          attachments: [message()],
          hook_results: [message()],
          user_display_message: String.t() | nil,
          pre_compact_token_count: non_neg_integer(),
          post_compact_token_count: non_neg_integer(),
          true_post_compact_token_count: non_neg_integer()
        }

  @type recompaction_info :: %{
          is_recompaction_in_chain: boolean(),
          turns_since_previous_compact: integer(),
          previous_compact_turn_id: String.t() | nil,
          auto_compact_threshold: non_neg_integer(),
          query_source: String.t() | nil
        }

  @type compact_strategy :: :full | :partial_from | :partial_up_to

  @type auto_compact_tracking :: %{
          compacted: boolean(),
          turn_counter: non_neg_integer(),
          turn_id: String.t(),
          consecutive_failures: non_neg_integer()
        }

  # ── Public API ───────────────────────────────────────────────────────────────

  @doc """
  Strip image and document blocks from user messages.

  Images and documents are not needed for generating a conversation summary
  and can cause the compaction API call itself to hit prompt-too-long.
  Replaced with `[image]` / `[document]` text markers.

  Only user messages contain images (assistant messages contain text, tool_use,
  and thinking blocks but never image blocks).
  """
  @spec strip_images_from_messages([message()]) :: [message()]
  def strip_images_from_messages(messages) do
    Enum.map(messages, fn msg ->
      if msg[:role] != :user and msg["role"] != "user" do
        msg
      else
        content = msg[:content] || msg["content"]
        strip_images_from_content(msg, content)
      end
    end)
  end

  @doc """
  Build the ordered post-compact message list from a `compaction_result`.

  Order: boundary_marker, summary_messages, messages_to_keep, attachments, hook_results.
  """
  @spec build_post_compact_messages(compaction_result()) :: [message()]
  def build_post_compact_messages(result) do
    [result.boundary_marker] ++
      result.summary_messages ++
      (result.messages_to_keep || []) ++
      result.attachments ++
      result.hook_results
  end

  @doc """
  Merge user-supplied custom instructions with hook-provided instructions.

  User instructions precede hook instructions; empty strings normalise to `nil`.
  """
  @spec merge_hook_instructions(String.t() | nil, String.t() | nil) :: String.t() | nil
  def merge_hook_instructions(nil, nil), do: nil
  def merge_hook_instructions(user, nil), do: user
  def merge_hook_instructions(nil, hook), do: hook

  def merge_hook_instructions(user, hook) do
    "#{user}\n\n#{hook}"
  end

  @doc """
  Full compaction: summarise all messages and replace them with the summary.

  `opts`:
    - `:custom_instructions` — extra instructions appended to the compact prompt
    - `:suppress_follow_up_questions` — ask model to resume without asking (auto-compact)
    - `:is_auto_compact` — true when triggered automatically
    - `:recompaction_info` — tracking metadata for analytics
    - `:model` — model to use for summary generation (defaults to current model)

  Returns `{:ok, compaction_result()}` or `{:error, reason}`.
  """
  @spec compact_messages([message()], map(), keyword()) ::
          {:ok, compaction_result()} | {:error, String.t()}
  def compact_messages(messages, context, opts \\ []) do
    if messages == [] do
      {:error, "Not enough messages to compact."}
    else
      pre_token_count = TokenBudget.estimate_messages_tokens(messages)
      custom_instructions = opts[:custom_instructions]
      suppress_follow_up = opts[:suppress_follow_up_questions] || false
      is_auto = opts[:is_auto_compact] || false
      model = opts[:model] || Map.get(context, :model, "claude-sonnet-4-5")

      compact_prompt = Prompt.get_compact_prompt(custom_instructions)

      do_compact_with_ptl_retry(
        messages,
        compact_prompt,
        model,
        context,
        pre_token_count,
        suppress_follow_up,
        is_auto
      )
    end
  end

  @doc """
  Partial compaction: summarise only a slice of the conversation.

  `direction`:
    - `:from`   — summarise messages at and after `pivot_index`; keep earlier messages
    - `:up_to`  — summarise messages before `pivot_index`; keep later messages

  Returns `{:ok, compaction_result()}` or `{:error, reason}`.
  """
  @spec partial_compact_messages([message()], non_neg_integer(), map(), keyword()) ::
          {:ok, compaction_result()} | {:error, String.t()}
  def partial_compact_messages(all_messages, pivot_index, context, opts \\ []) do
    direction = opts[:direction] || :from
    user_feedback = opts[:user_feedback]
    model = opts[:model] || Map.get(context, :model, "claude-sonnet-4-5")

    {messages_to_summarize, messages_to_keep} =
      split_messages_for_partial(all_messages, pivot_index, direction)

    if messages_to_summarize == [] do
      msg =
        if direction == :up_to,
          do: "Nothing to summarize before the selected message.",
          else: "Nothing to summarize after the selected message."

      {:error, msg}
    else
      pre_token_count = TokenBudget.estimate_messages_tokens(all_messages)

      custom_instructions =
        case user_feedback do
          nil -> nil
          fb -> "User context: #{fb}"
        end

      compact_prompt = Prompt.get_partial_compact_prompt(custom_instructions, direction)

      api_messages =
        if direction == :up_to, do: messages_to_summarize, else: all_messages

      do_partial_compact(
        api_messages,
        messages_to_keep,
        messages_to_summarize,
        compact_prompt,
        model,
        context,
        pre_token_count,
        user_feedback,
        direction
      )
    end
  end

  @doc """
  Auto-compact: check whether compaction is needed and run it if so.

  Returns `{:ok, :compacted, result}`, `{:ok, :no_op}`, or `{:error, reason}`.
  `tracking` is updated with the new consecutive_failures count.
  """
  @spec auto_compact([message()], map(), keyword()) ::
          {:ok, :compacted, compaction_result()} | {:ok, :no_op} | {:error, String.t()}
  def auto_compact(messages, context, opts \\ []) do
    model = opts[:model] || Map.get(context, :model, "claude-sonnet-4-5")
    api_token_count = opts[:api_token_count]
    snip_freed = opts[:snip_freed] || 0
    tracking = opts[:tracking]

    cond do
      System.get_env("DISABLE_COMPACT") in ["1", "true"] ->
        {:ok, :no_op}

      circuit_breaker_tripped?(tracking) ->
        {:ok, :no_op}

      not auto_compact_enabled?() ->
        {:ok, :no_op}

      not TokenBudget.should_compact?(messages, model, api_token_count, snip_freed) ->
        {:ok, :no_op}

      true ->
        run_auto_compact(messages, model, context, tracking)
    end
  end

  @doc """
  Drop the oldest API-round groups to reduce token count for a PTL retry.

  Returns the truncated message list (with synthetic marker prepended when
  needed) or `nil` when nothing can be dropped.

  Mirrors `truncateHeadForPTLRetry` in compact.ts.
  """
  @spec truncate_head_for_ptl_retry([message()], non_neg_integer() | nil) ::
          [message()] | nil
  def truncate_head_for_ptl_retry(messages, token_gap \\ nil) do
    # Strip our own synthetic marker from a previous retry before grouping.
    input =
      case messages do
        [%{role: :user, content: @ptl_retry_marker, is_meta: true} | rest] -> rest
        [%{"role" => "user", "content" => @ptl_retry_marker} | rest] -> rest
        _ -> messages
      end

    groups = group_messages_by_api_round(input)

    if length(groups) < 2 do
      nil
    else
      drop_count =
        case token_gap do
          nil ->
            max(1, floor(length(groups) * 0.2))

          gap ->
            calculate_drop_count(groups, gap)
        end

      drop_count = min(drop_count, length(groups) - 1)

      if drop_count < 1 do
        nil
      else
        sliced = groups |> Enum.drop(drop_count) |> List.flatten()

        # The API requires the first message to be role=user.
        # If we dropped everything up to (and including) the first user message,
        # prepend a synthetic marker.
        case sliced do
          [%{role: :assistant} | _] ->
            [user_message(@ptl_retry_marker, is_meta: true) | sliced]

          [%{"role" => "assistant"} | _] ->
            [user_message(@ptl_retry_marker, is_meta: true) | sliced]

          _ ->
            sliced
        end
      end
    end
  end

  # ── Private: compaction execution ────────────────────────────────────────────

  defp do_compact_with_ptl_retry(
         messages,
         compact_prompt,
         model,
         context,
         pre_token_count,
         suppress_follow_up,
         is_auto
       ) do
    Enum.reduce_while(1..(@max_ptl_retries + 1), {:initial, messages}, fn attempt, acc ->
      msgs =
        case acc do
          {:initial, m} -> m
          {:retry, m} -> m
        end

      case call_compaction_api(msgs, compact_prompt, model, context) do
        {:ok, summary_text} ->
          result =
            build_compaction_result(
              summary_text,
              pre_token_count,
              suppress_follow_up,
              is_auto,
              nil
            )

          {:halt, {:ok, result}}

        {:error, :prompt_too_long} when attempt <= @max_ptl_retries ->
          case truncate_head_for_ptl_retry(msgs) do
            nil ->
              {:halt, {:error, "Conversation too long. Press esc twice to go up a few messages and try again."}}

            truncated ->
              Logger.debug("[Compact] PTL retry #{attempt}, dropped #{length(msgs) - length(truncated)} messages")
              {:cont, {:retry, truncated}}
          end

        {:error, :prompt_too_long} ->
          {:halt, {:error, "Conversation too long. Press esc twice to go up a few messages and try again."}}

        {:error, reason} ->
          {:halt, {:error, to_string(reason)}}
      end
    end)
    |> then(fn
      {:initial, _} -> {:error, "Compaction failed"}
      {:retry, _} -> {:error, "Compaction failed after retries"}
      other -> other
    end)
  end

  defp do_partial_compact(
         api_messages,
         messages_to_keep,
         messages_to_summarize,
         compact_prompt,
         model,
         context,
         pre_token_count,
         user_feedback,
         direction
       ) do
    with {:ok, summary_text} <-
           call_compaction_api(api_messages, compact_prompt, model, context) do
      boundary = create_compact_boundary_marker(:manual, pre_token_count)

      summary_content =
        Prompt.get_compact_user_summary_message(
          summary_text,
          false,
          nil
        )

      summary_messages = [
        %{
          role: :user,
          content: summary_content,
          is_compact_summary: true,
          summarize_metadata: %{
            messages_summarized: length(messages_to_summarize),
            user_context: user_feedback,
            direction: direction
          }
        }
      ]

      true_post_token_count =
        TokenBudget.estimate_messages_tokens(
          [boundary | summary_messages] ++ messages_to_keep
        )

      result = %{
        boundary_marker: boundary,
        summary_messages: summary_messages,
        messages_to_keep: messages_to_keep,
        attachments: [],
        hook_results: [],
        user_display_message: nil,
        pre_compact_token_count: pre_token_count,
        post_compact_token_count: true_post_token_count,
        true_post_compact_token_count: true_post_token_count
      }

      {:ok, result}
    end
  end

  defp run_auto_compact(messages, model, context, tracking) do
    recompaction_info = %{
      is_recompaction_in_chain: tracking != nil and tracking.compacted,
      turns_since_previous_compact: if(tracking, do: tracking.turn_counter, else: -1),
      previous_compact_turn_id: if(tracking, do: tracking.turn_id, else: nil),
      auto_compact_threshold: TokenBudget.autocompact_threshold(model),
      query_source: nil
    }

    opts = [
      suppress_follow_up_questions: true,
      is_auto_compact: true,
      model: model,
      recompaction_info: recompaction_info
    ]

    case compact_messages(messages, context, opts) do
      {:ok, result} ->
        {:ok, :compacted, result}

      {:error, reason} ->
        Logger.warning("[Compact] Auto-compact failed: #{reason}")
        {:error, reason}
    end
  end

  # ── Private: API call placeholder ────────────────────────────────────────────

  # Call the Anthropic API to generate a compaction summary.
  # In the full system this delegates to ClaudeCode.Services.API.
  # For now we return a stub response; the real implementation wires in
  # the streaming query machinery from query.ex.
  defp call_compaction_api(messages, compact_prompt, model, context) do
    # The real module is ClaudeCode.Services.API.Client — ClaudeCode.Services.API does not exist.
    api_mod = Map.get(context, :api_module, ClaudeCode.Services.API.Client)

    summarize_messages =
      strip_images_from_messages(messages) ++
        [%{role: :user, content: compact_prompt}]

    system =
      "You are a helpful AI assistant tasked with summarizing conversations."

    request = %{
      model: model,
      messages: summarize_messages,
      system: system,
      max_tokens: @compact_max_output_tokens
    }

    case api_mod.messages(request) do
      {:ok, %{content: [%{type: :text, text: text} | _]}} ->
        validate_summary(text)

      {:ok, %{"content" => [%{"type" => "text", "text" => text} | _]}} ->
        validate_summary(text)

      {:error, %{type: :prompt_too_long}} ->
        {:error, :prompt_too_long}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    err ->
      Logger.error("[Compact] API call failed: #{inspect(err)}")
      {:error, "API call failed: #{inspect(err)}"}
  end

  defp validate_summary(text) do
    cond do
      is_nil(text) or text == "" ->
        {:error, "Failed to generate conversation summary — response did not contain valid text content"}

      String.starts_with?(text, "API Error:") ->
        {:error, text}

      true ->
        {:ok, text}
    end
  end

  # ── Private: result builders ─────────────────────────────────────────────────

  defp build_compaction_result(summary_text, pre_token_count, suppress_follow_up, _is_auto, _transcript_path) do
    boundary = create_compact_boundary_marker(:auto, pre_token_count)

    summary_content =
      Prompt.get_compact_user_summary_message(
        summary_text,
        suppress_follow_up,
        nil
      )

    summary_messages = [
      %{
        role: :user,
        content: summary_content,
        is_compact_summary: true,
        is_visible_in_transcript_only: true
      }
    ]

    true_post_token_count =
      TokenBudget.estimate_messages_tokens([boundary | summary_messages])

    %{
      boundary_marker: boundary,
      summary_messages: summary_messages,
      messages_to_keep: nil,
      attachments: [],
      hook_results: [],
      user_display_message: nil,
      pre_compact_token_count: pre_token_count,
      post_compact_token_count: true_post_token_count,
      true_post_compact_token_count: true_post_token_count
    }
  end

  defp create_compact_boundary_marker(trigger, pre_token_count) do
    %{
      role: :system,
      content: "[compact boundary]",
      type: :compact_boundary,
      compact_metadata: %{
        trigger: trigger,
        pre_compact_token_count: pre_token_count,
        timestamp: System.system_time(:millisecond)
      }
    }
  end

  # ── Private: message splitting ───────────────────────────────────────────────

  defp split_messages_for_partial(messages, pivot_index, :from) do
    to_summarize = Enum.slice(messages, pivot_index, length(messages))
    to_keep = Enum.slice(messages, 0, pivot_index)
    {to_summarize, to_keep}
  end

  defp split_messages_for_partial(messages, pivot_index, :up_to) do
    to_summarize = Enum.slice(messages, 0, pivot_index)

    to_keep =
      messages
      |> Enum.slice(pivot_index, length(messages))
      |> Enum.reject(fn m ->
        m[:type] == :compact_boundary or
          m["type"] == "compact_boundary" or
          m[:is_compact_summary] or
          m["is_compact_summary"]
      end)

    {to_summarize, to_keep}
  end

  # ── Private: message grouping ────────────────────────────────────────────────

  # Group messages into "API rounds" (user → assistant pairs, including tool turns).
  # Mirrors groupMessagesByApiRound in grouping.ts.
  defp group_messages_by_api_round(messages) do
    Enum.chunk_while(
      messages,
      [],
      fn msg, acc ->
        role = msg[:role] || msg["role"]

        cond do
          # A new user message starts a new round when we already have content
          role == :user and acc != [] ->
            {:cont, Enum.reverse(acc), [msg]}

          role == "user" and acc != [] ->
            {:cont, Enum.reverse(acc), [msg]}

          true ->
            {:cont, [msg | acc]}
        end
      end,
      fn
        [] -> {:cont, []}
        acc -> {:cont, Enum.reverse(acc), []}
      end
    )
    |> Enum.reject(&(&1 == []))
  end

  defp calculate_drop_count(groups, token_gap) do
    groups
    |> Enum.reduce_while({0, 0}, fn group, {acc_tokens, acc_count} ->
      group_tokens = TokenBudget.estimate_messages_tokens(group)
      new_tokens = acc_tokens + group_tokens
      new_count = acc_count + 1

      if new_tokens >= token_gap do
        {:halt, {new_tokens, new_count}}
      else
        {:cont, {new_tokens, new_count}}
      end
    end)
    |> elem(1)
  end

  # ── Private: image stripping ─────────────────────────────────────────────────

  defp strip_images_from_content(msg, content) when is_list(content) do
    {new_content, changed} =
      Enum.map_reduce(content, false, fn block, changed ->
        block_type = block[:type] || block["type"]

        cond do
          block_type == :image or block_type == "image" ->
            {%{type: :text, text: "[image]"}, true}

          block_type == :document or block_type == "document" ->
            {%{type: :text, text: "[document]"}, true}

          block_type == :tool_result or block_type == "tool_result" ->
            strip_tool_result_images(block, changed)

          true ->
            {block, changed}
        end
      end)

    if changed do
      Map.merge(msg, %{content: new_content})
    else
      msg
    end
  end

  defp strip_images_from_content(msg, _content), do: msg

  defp strip_tool_result_images(block, changed) do
    inner = block[:content] || block["content"]

    if is_list(inner) do
      {new_inner, inner_changed} =
        Enum.map_reduce(inner, false, fn item, c ->
          t = item[:type] || item["type"]

          if t == :image or t == "image" do
            {%{type: :text, text: "[image]"}, true}
          else
            {item, c}
          end
        end)

      if inner_changed do
        {Map.merge(block, %{content: new_inner}), true}
      else
        {block, changed}
      end
    else
      {block, changed}
    end
  end

  # ── Private: helpers ─────────────────────────────────────────────────────────

  defp user_message(content, extra \\ []) do
    base = %{role: :user, content: content}
    Enum.into(extra, base)
  end

  defp circuit_breaker_tripped?(nil), do: false

  defp circuit_breaker_tripped?(%{consecutive_failures: n})
       when n >= @max_consecutive_failures,
       do: true

  defp circuit_breaker_tripped?(_), do: false

  defp auto_compact_enabled? do
    disable_compact = System.get_env("DISABLE_COMPACT") in ["1", "true"]
    disable_auto = System.get_env("DISABLE_AUTO_COMPACT") in ["1", "true"]

    if disable_compact or disable_auto do
      false
    else
      config = ClaudeCode.Utils.Config.get_global_config()
      Map.get(config, :auto_compact_enabled, true)
    end
  end
end
