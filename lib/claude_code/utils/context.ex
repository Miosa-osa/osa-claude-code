defmodule ClaudeCode.Utils.Context do
  @moduledoc """
  Model context window and output token limit utilities.

  Ported from: src/utils/context.ts

  ## Overview

  Provides constants and helpers for resolving a model's context window size
  and maximum output token limits based on model name patterns and runtime
  configuration.

  The `[1m]` suffix in a model string is a client-side explicit opt-in for
  the 1 M-token context window.  An operator can also disable 1 M context
  entirely via the `CLAUDE_CODE_DISABLE_1M_CONTEXT` environment variable.

  ## Constants

    * `model_context_window_default/0` — 200,000 tokens (default for all models)
    * `compact_max_output_tokens/0` — 20,000 tokens (compact operation cap)
    * `capped_default_max_tokens/0` — 8,000 tokens (slot-reservation cap)
    * `escalated_max_tokens/0` — 64,000 tokens (after escalation)

  ## Key Functions

    * `is_1m_context_disabled/0` — True when `CLAUDE_CODE_DISABLE_1M_CONTEXT` is set.
    * `has_1m_context/1` — True when the model string contains `[1m]`.
    * `get_context_window_for_model/2` — Resolves context window size for a model.
    * `calculate_context_percentages/2` — Returns used/remaining context percentages.
    * `get_model_max_output_tokens/1` — Returns `{default, upper_limit}` for a model.
    * `get_max_thinking_tokens_for_model/1` — Returns the max thinking budget.
  """

  @model_context_window_default 200_000
  @compact_max_output_tokens 20_000
  @max_output_tokens_default 32_000
  @max_output_tokens_upper_limit 64_000
  @capped_default_max_tokens 8_000
  @escalated_max_tokens 64_000

  @doc "Returns the default model context window size (200,000 tokens)."
  @spec model_context_window_default() :: pos_integer()
  def model_context_window_default, do: @model_context_window_default

  @doc "Returns the max output tokens for compact operations (20,000)."
  @spec compact_max_output_tokens() :: pos_integer()
  def compact_max_output_tokens, do: @compact_max_output_tokens

  @doc "Returns the capped default max tokens for slot-reservation (8,000)."
  @spec capped_default_max_tokens() :: pos_integer()
  def capped_default_max_tokens, do: @capped_default_max_tokens

  @doc "Returns the escalated max tokens after retry (64,000)."
  @spec escalated_max_tokens() :: pos_integer()
  def escalated_max_tokens, do: @escalated_max_tokens

  @doc """
  Returns true when the `CLAUDE_CODE_DISABLE_1M_CONTEXT` environment variable
  is set to a truthy value.
  """
  @spec is_1m_context_disabled() :: boolean()
  def is_1m_context_disabled do
    val = System.get_env("CLAUDE_CODE_DISABLE_1M_CONTEXT") || ""
    val not in ["", "0", "false", "no"]
  end

  @doc """
  Returns true when `model` contains the `[1m]` suffix (case-insensitive),
  indicating an explicit client-side opt-in for 1 M-token context.

  Always returns false when 1 M context is globally disabled.
  """
  @spec has_1m_context(String.t()) :: boolean()
  def has_1m_context(model) when is_binary(model) do
    if is_1m_context_disabled() do
      false
    else
      model =~ ~r/\[1m\]/i
    end
  end

  @doc """
  Returns true when `model` supports the 1 M-token context window.

  Currently applies to `claude-sonnet-4` and `opus-4-6` models.  Always
  returns false when 1 M context is globally disabled.
  """
  @spec model_supports_1m(String.t()) :: boolean()
  def model_supports_1m(model) when is_binary(model) do
    if is_1m_context_disabled() do
      false
    else
      canonical = canonical_name(model)
      String.contains?(canonical, "claude-sonnet-4") or
        String.contains?(canonical, "opus-4-6")
    end
  end

  @doc """
  Resolves the context window size (in tokens) for `model`.

  Resolution order:
  1. `CLAUDE_CODE_MAX_CONTEXT_TOKENS` env override (ant users only)
  2. `[1m]` suffix in model name
  3. `betas` list containing the `interleaved-thinking-2024-11-01` header
  4. Default 200,000

  ## Parameters

    * `model` — Model identifier string.
    * `betas` — Optional list of beta header strings active for the request.
  """
  @spec get_context_window_for_model(String.t(), [String.t()]) :: pos_integer()
  def get_context_window_for_model(model, betas \\ []) when is_binary(model) do
    # Ant-only env override
    if System.get_env("USER_TYPE") == "ant" do
      case System.get_env("CLAUDE_CODE_MAX_CONTEXT_TOKENS") do
        nil ->
          :continue

        val ->
          case Integer.parse(val) do
            {n, ""} when n > 0 ->
              n

            _ ->
              :continue
          end
      end
    end
    |> case do
      n when is_integer(n) ->
        n

      _ ->
        cond do
          has_1m_context(model) ->
            1_000_000

          Enum.member?(betas, "interleaved-thinking-2024-11-01") and
              model_supports_1m(model) ->
            1_000_000

          true ->
            @model_context_window_default
        end
    end
  end

  @doc """
  Calculates context usage percentages from token counts.

  Returns `%{used: non_neg_integer() | nil, remaining: non_neg_integer() | nil}`.
  Both values are `nil` when `current_usage` is `nil`.

  `used` is clamped to `[0, 100]`.
  """
  @spec calculate_context_percentages(
          %{
            input_tokens: non_neg_integer(),
            cache_creation_input_tokens: non_neg_integer(),
            cache_read_input_tokens: non_neg_integer()
          }
          | nil,
          pos_integer()
        ) :: %{used: non_neg_integer() | nil, remaining: non_neg_integer() | nil}
  def calculate_context_percentages(nil, _context_window_size) do
    %{used: nil, remaining: nil}
  end

  def calculate_context_percentages(current_usage, context_window_size)
      when is_map(current_usage) and is_integer(context_window_size) and context_window_size > 0 do
    total_input =
      Map.get(current_usage, :input_tokens, 0) +
        Map.get(current_usage, :cache_creation_input_tokens, 0) +
        Map.get(current_usage, :cache_read_input_tokens, 0)

    used_pct = round(total_input / context_window_size * 100)
    clamped = max(0, min(100, used_pct))

    %{used: clamped, remaining: 100 - clamped}
  end

  @doc """
  Returns the default and upper-limit max output tokens for `model`.

  Returns `%{default: non_neg_integer(), upper_limit: non_neg_integer()}`.
  """
  @spec get_model_max_output_tokens(String.t()) :: %{
          default: pos_integer(),
          upper_limit: pos_integer()
        }
  def get_model_max_output_tokens(model) when is_binary(model) do
    m = canonical_name(model)

    {default_tokens, upper_limit} =
      cond do
        String.contains?(m, "opus-4-6") ->
          {64_000, 128_000}

        String.contains?(m, "sonnet-4-6") ->
          {32_000, 128_000}

        String.contains?(m, "opus-4-5") or String.contains?(m, "sonnet-4") or
            String.contains?(m, "haiku-4") ->
          {32_000, 64_000}

        String.contains?(m, "opus-4-1") or String.contains?(m, "opus-4") ->
          {32_000, 32_000}

        String.contains?(m, "claude-3-opus") ->
          {4_096, 4_096}

        String.contains?(m, "claude-3-sonnet") ->
          {8_192, 8_192}

        String.contains?(m, "claude-3-haiku") ->
          {4_096, 4_096}

        String.contains?(m, "3-5-sonnet") or String.contains?(m, "3-5-haiku") ->
          {8_192, 8_192}

        String.contains?(m, "3-7-sonnet") ->
          {32_000, 64_000}

        true ->
          {@max_output_tokens_default, @max_output_tokens_upper_limit}
      end

    %{default: default_tokens, upper_limit: upper_limit}
  end

  @doc """
  Returns the maximum thinking budget tokens for `model`.

  This is `upper_limit - 1` from `get_model_max_output_tokens/1`.

  Deprecated since newer models use adaptive thinking rather than a strict
  budget.
  """
  @spec get_max_thinking_tokens_for_model(String.t()) :: pos_integer()
  def get_max_thinking_tokens_for_model(model) when is_binary(model) do
    %{upper_limit: upper} = get_model_max_output_tokens(model)
    upper - 1
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  # Converts a model name to a canonical lowercase form for pattern matching.
  @spec canonical_name(String.t()) :: String.t()
  defp canonical_name(model) do
    model
    |> String.downcase()
    |> then(fn m ->
      # Strip API gateway prefixes (e.g. "us.anthropic.claude-..." -> "claude-...")
      Regex.replace(~r/^(?:us\.|eu\.)?(?:anthropic\.)?/, m, "")
    end)
  end
end
