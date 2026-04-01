defmodule ClaudeCode.Utils.TokenBudget do
  @moduledoc """
  Token budget tracking and estimation for context window management.

  Ported from:
    src/services/compact/autoCompact.ts  — thresholds, warnings, auto-compact checks
    src/utils/tokens.ts                  — token counting helpers
    src/utils/context.ts                 — context window sizes per model

  The design mirrors the TS source exactly: token counts are rough estimates
  based on character-to-token ratios (4 chars ≈ 1 token). The API returns
  precise counts in response metadata; those are stored in session state and
  win over estimates when present.

  ## Budget layout

  For a model with a 200K context window the effective window after reserving
  output headroom is ~180K. Compaction triggers at effective_window - 13K buffer
  (~167K). Warning/error thresholds sit 20K below the compaction trigger.

  ## Usage

    iex> TokenBudget.estimate_tokens("hello world")
    3

    iex> TokenBudget.should_compact?(messages, "claude-3-5-sonnet-20241022")
    false
  """

  alias ClaudeCode.Types

  # Compaction fires this many tokens before the effective window fills.
  @autocompact_buffer 13_000

  # Warning and error banners appear this many tokens before the compaction
  # trigger — both use the same gap so the banner and trigger coincide.
  @warning_buffer 20_000
  @error_buffer 20_000

  # Minimum slack kept for manual /compact even when auto-compact is disabled.
  @manual_compact_buffer 3_000

  # Reserve this many tokens for the summary output (p99.99 of observed output
  # is 17,387 tokens; we round up to 20K).
  @max_output_reserve 20_000

  # Rough character-to-token ratio used by the TS source
  @chars_per_token 4

  # Model context windows — matches getContextWindowForModel in context.ts.
  # Keys are model alias prefixes; the first prefix-match wins.
  @context_windows %{
    "claude-opus-4"           => 200_000,
    "claude-sonnet-4"         => 200_000,
    "claude-haiku-4"          => 200_000,
    "claude-3-5-sonnet"       => 200_000,
    "claude-3-5-haiku"        => 200_000,
    "claude-3-opus"           => 200_000,
    "claude-3-sonnet"         => 200_000,
    "claude-3-haiku"          => 200_000,
    "claude-2"                => 100_000,
    "claude-instant"          => 100_000
  }

  # Max output tokens per model (used to compute @max_output_reserve cap).
  @max_output_tokens %{
    "claude-opus-4"     => 32_000,
    "claude-sonnet-4"   => 64_000,
    "claude-haiku-4"    => 8_000,
    "claude-3-5-sonnet" => 8_192,
    "claude-3-5-haiku"  => 8_192,
    "claude-3-opus"     => 4_096,
    "claude-3-sonnet"   => 4_096,
    "claude-3-haiku"    => 4_096
  }

  @default_context_window 200_000
  @default_max_output 8_192

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type message :: Types.message()

  @type token_warning_state :: %{
          percent_left: non_neg_integer(),
          above_warning_threshold: boolean(),
          above_error_threshold: boolean(),
          above_autocompact_threshold: boolean(),
          at_blocking_limit: boolean()
        }

  @type budget :: %{
          system_prompt: non_neg_integer(),
          history: non_neg_integer(),
          tools: non_neg_integer(),
          remaining: non_neg_integer(),
          total: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Rough token estimate for a plain string.

  Uses 4 characters per token, matching roughTokenCountEstimation in the TS
  source. Accurate to within ~20% for English prose; structured data may vary.
  """
  @spec estimate_tokens(String.t()) :: non_neg_integer()
  def estimate_tokens(text) when is_binary(text) do
    max(1, div(byte_size(text), @chars_per_token))
  end

  @doc """
  Rough token estimate for a list of messages.

  Serialises each message to JSON, then applies the character-based heuristic.
  Equivalent to roughTokenCountEstimationForMessages in the TS source.
  """
  @spec estimate_messages_tokens([message()]) :: non_neg_integer()
  def estimate_messages_tokens(messages) when is_list(messages) do
    messages
    |> Enum.map(&message_to_text/1)
    |> Enum.map(&estimate_tokens/1)
    |> Enum.sum()
  end

  @doc """
  Returns the full context window size for `model` (input + output).
  """
  @spec context_window_for_model(String.t()) :: non_neg_integer()
  def context_window_for_model(model) when is_binary(model) do
    env_override = System.get_env("CLAUDE_CODE_AUTO_COMPACT_WINDOW")

    base =
      @context_windows
      |> Enum.find_value(@default_context_window, fn {prefix, size} ->
        if String.starts_with?(model, prefix), do: size
      end)

    case env_override && Integer.parse(env_override) do
      {n, ""} when n > 0 -> min(base, n)
      _ -> base
    end
  end

  @doc """
  Returns the effective context window — the space available for conversation
  history after reserving room for the model's summary output.
  """
  @spec effective_context_window(String.t()) :: non_neg_integer()
  def effective_context_window(model) when is_binary(model) do
    max_out = max_output_for_model(model)
    reserve = min(max_out, @max_output_reserve)
    context_window_for_model(model) - reserve
  end

  @doc """
  The token count at which auto-compact should fire.

  Formula: effective_window - autocompact_buffer, with optional
  CLAUDE_AUTOCOMPACT_PCT_OVERRIDE environment variable support.
  """
  @spec autocompact_threshold(String.t()) :: non_neg_integer()
  def autocompact_threshold(model) when is_binary(model) do
    effective = effective_context_window(model)
    default_threshold = effective - @autocompact_buffer

    case System.get_env("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE") do
      nil ->
        default_threshold

      pct_str ->
        case Float.parse(pct_str) do
          {pct, ""} when pct > 0.0 and pct <= 100.0 ->
            pct_threshold = floor(effective * pct / 100)
            min(pct_threshold, default_threshold)

          _ ->
            default_threshold
        end
    end
  end

  @doc """
  Returns the warning state for a given token count and model.

  Mirrors calculateTokenWarningState in autoCompact.ts.
  """
  @spec token_warning_state(non_neg_integer(), String.t(), boolean()) ::
          token_warning_state()
  def token_warning_state(token_count, model, auto_compact_enabled \\ true) do
    threshold =
      if auto_compact_enabled do
        autocompact_threshold(model)
      else
        effective_context_window(model)
      end

    autocompact_threshold = autocompact_threshold(model)
    effective = effective_context_window(model)

    blocking_limit =
      case System.get_env("CLAUDE_CODE_BLOCKING_LIMIT_OVERRIDE") do
        nil -> effective - @manual_compact_buffer
        str -> parse_positive_integer(str, effective - @manual_compact_buffer)
      end

    percent_left =
      max(0, round((threshold - token_count) / threshold * 100))

    %{
      percent_left: percent_left,
      above_warning_threshold: token_count >= threshold - @warning_buffer,
      above_error_threshold: token_count >= threshold - @error_buffer,
      above_autocompact_threshold:
        auto_compact_enabled and token_count >= autocompact_threshold,
      at_blocking_limit: token_count >= blocking_limit
    }
  end

  @doc """
  Returns true when the message list exceeds the auto-compact threshold.

  Pass `api_token_count` from the last API response when available — it is
  more accurate than the character estimate because it includes system prompt
  and tool-schema tokens not visible in the message list alone.
  """
  @spec should_compact?(
          [message()],
          String.t(),
          non_neg_integer() | nil,
          non_neg_integer()
        ) :: boolean()
  def should_compact?(messages, model, api_token_count \\ nil, snip_freed \\ 0) do
    token_count =
      if api_token_count do
        api_token_count
      else
        estimate_messages_tokens(messages) - snip_freed
      end

    state = token_warning_state(token_count, model, true)
    state.above_autocompact_threshold
  end

  @doc """
  Allocates the token budget across system prompt, history, and tools.

  The budget is a planning aid; actual token counts are determined by the API.
  """
  @spec allocate(String.t(), non_neg_integer(), non_neg_integer()) :: budget()
  def allocate(model, system_prompt_tokens, tools_tokens) do
    total = effective_context_window(model)
    system_prompt_tokens = min(system_prompt_tokens, div(total, 4))
    tools_tokens = min(tools_tokens, div(total, 8))
    history = total - system_prompt_tokens - tools_tokens

    %{
      system_prompt: system_prompt_tokens,
      history: max(0, history),
      tools: tools_tokens,
      remaining: max(0, history),
      total: total
    }
  end

  @doc """
  Returns true when `consumed_tokens` leaves less remaining budget than the
  compaction buffer — i.e., compaction should fire soon.
  """
  @spec near_limit?(non_neg_integer(), String.t()) :: boolean()
  def near_limit?(consumed_tokens, model) do
    effective = effective_context_window(model)
    consumed_tokens >= effective - @autocompact_buffer
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp max_output_for_model(model) do
    @max_output_tokens
    |> Enum.find_value(@default_max_output, fn {prefix, size} ->
      if String.starts_with?(model, prefix), do: size
    end)
  end

  # Flatten a message to a plain string for token estimation.
  defp message_to_text(%{content: content}) when is_binary(content), do: content

  defp message_to_text(%{content: blocks}) when is_list(blocks) do
    Enum.map_join(blocks, "\n", &block_to_text/1)
  end

  defp message_to_text(_), do: ""

  defp block_to_text(%{type: :text, text: t}), do: t
  defp block_to_text(%{"type" => "text", "text" => t}), do: t

  defp block_to_text(%{type: :tool_use, name: n, input: i}) do
    encoded =
      try do
        Jason.encode!(i)
      rescue
        _ -> inspect(i)
      end

    "#{n}: #{encoded}"
  end

  defp block_to_text(%{"type" => "tool_use", "name" => n, "input" => i}) do
    encoded =
      try do
        Jason.encode!(i)
      rescue
        _ -> inspect(i)
      end

    "#{n}: #{encoded}"
  end

  defp block_to_text(%{type: :tool_result, content: c}) when is_binary(c), do: c

  defp block_to_text(%{"type" => "tool_result", "content" => c}) when is_binary(c),
    do: c

  defp block_to_text(%{type: :tool_result, content: blocks}) when is_list(blocks),
    do: Enum.map_join(blocks, "\n", &block_to_text/1)

  defp block_to_text(%{"type" => "tool_result", "content" => blocks})
       when is_list(blocks),
       do: Enum.map_join(blocks, "\n", &block_to_text/1)

  defp block_to_text(%{type: :thinking, thinking: t}), do: t
  defp block_to_text(%{"type" => "thinking", "thinking" => t}), do: t
  defp block_to_text(_), do: ""

  defp parse_positive_integer(str, default) do
    case Integer.parse(str) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end
end
