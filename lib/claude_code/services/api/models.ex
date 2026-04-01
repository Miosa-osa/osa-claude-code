defmodule ClaudeCode.Services.API.Models do
  @moduledoc """
  Model definitions, capabilities, token limits, and cost information.

  All cost figures are USD per million tokens unless noted otherwise.
  Prices sourced from https://docs.anthropic.com/en/docs/models-overview

  Ported from: src/utils/context.ts, src/utils/modelCost.ts,
               src/utils/model/model.ts, src/utils/thinking.ts
  """

  # ── Model ID Aliases ───────────────────────────────────────────────────

  # Current default models (kept in sync with upstream defaults)
  @default_opus "claude-opus-4-5"
  @default_sonnet "claude-sonnet-4-5"
  @default_haiku "claude-haiku-4-5"
  @small_fast_model "claude-haiku-4-5"

  # Legacy 3.x models still in active use
  @claude_3_5_sonnet "claude-3-5-sonnet-20241022"
  @claude_3_5_haiku "claude-3-5-haiku-20241022"
  @claude_3_7_sonnet "claude-3-7-sonnet-20250219"
  @claude_3_opus "claude-3-opus-20240229"

  # ── Capability flags per model ─────────────────────────────────────────

  # Models that support extended thinking
  @thinking_models MapSet.new([
                     "claude-3-7-sonnet-20250219",
                     "claude-opus-4-5",
                     @claude_3_7_sonnet
                   ])

  # Models that support adaptive thinking (no explicit budget required)
  @adaptive_thinking_models MapSet.new([
                               "claude-opus-4-5",
                               "claude-sonnet-4-5"
                             ])

  # Models that support prompt caching
  @caching_models MapSet.new([
                    "claude-opus-4-5",
                    "claude-sonnet-4-5",
                    "claude-haiku-4-5",
                    @claude_3_5_sonnet,
                    @claude_3_5_haiku,
                    @claude_3_7_sonnet,
                    @claude_3_opus
                  ])

  # Per-model maximum output token limits
  # Models not listed fall back to 8192.
  @max_output_tokens %{
    "claude-opus-4-5" => 32_000,
    "claude-sonnet-4-5" => 64_000,
    "claude-haiku-4-5" => 16_000,
    "claude-3-7-sonnet-20250219" => 64_000,
    "claude-3-5-sonnet-20241022" => 8_192,
    "claude-3-5-haiku-20241022" => 8_192,
    "claude-3-opus-20240229" => 4_096
  }

  # Maximum context window sizes (input + output combined), in tokens
  @context_windows %{
    "claude-opus-4-5" => 200_000,
    "claude-sonnet-4-5" => 200_000,
    "claude-haiku-4-5" => 200_000,
    "claude-3-7-sonnet-20250219" => 200_000,
    "claude-3-5-sonnet-20241022" => 200_000,
    "claude-3-5-haiku-20241022" => 200_000,
    "claude-3-opus-20240229" => 200_000
  }

  # Default context window for unknown models
  @default_context_window 200_000

  # Maximum thinking token budget per model
  @max_thinking_tokens %{
    "claude-3-7-sonnet-20250219" => 64_000,
    "claude-opus-4-5" => 32_000,
    "claude-sonnet-4-5" => 16_000
  }

  @default_max_thinking_tokens 10_000

  # ── Cost tables (USD per million tokens) ──────────────────────────────

  # Structure: %{model => %{input: float, output: float,
  #                         cache_write: float, cache_read: float}}
  @costs %{
    "claude-opus-4-5" => %{
      input: 15.00,
      output: 75.00,
      cache_write: 18.75,
      cache_read: 1.50
    },
    "claude-sonnet-4-5" => %{
      input: 3.00,
      output: 15.00,
      cache_write: 3.75,
      cache_read: 0.30
    },
    "claude-haiku-4-5" => %{
      input: 0.80,
      output: 4.00,
      cache_write: 1.00,
      cache_read: 0.08
    },
    "claude-3-7-sonnet-20250219" => %{
      input: 3.00,
      output: 15.00,
      cache_write: 3.75,
      cache_read: 0.30
    },
    "claude-3-5-sonnet-20241022" => %{
      input: 3.00,
      output: 15.00,
      cache_write: 3.75,
      cache_read: 0.30
    },
    "claude-3-5-haiku-20241022" => %{
      input: 0.80,
      output: 4.00,
      cache_write: 1.00,
      cache_read: 0.08
    },
    "claude-3-opus-20240229" => %{
      input: 15.00,
      output: 75.00,
      cache_write: 18.75,
      cache_read: 1.50
    }
  }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc "Default Opus model identifier."
  @spec default_opus() :: String.t()
  def default_opus, do: @default_opus

  @doc "Default Sonnet model identifier."
  @spec default_sonnet() :: String.t()
  def default_sonnet, do: @default_sonnet

  @doc "Default Haiku model identifier."
  @spec default_haiku() :: String.t()
  def default_haiku, do: @default_haiku

  @doc "Small/fast model used for low-cost background tasks."
  @spec small_fast_model() :: String.t()
  def small_fast_model, do: @small_fast_model

  @doc "Returns true if the model supports extended thinking."
  @spec supports_thinking?(String.t()) :: boolean()
  def supports_thinking?(model) do
    MapSet.member?(@thinking_models, normalize(model))
  end

  @doc "Returns true if the model supports adaptive thinking (no explicit budget needed)."
  @spec supports_adaptive_thinking?(String.t()) :: boolean()
  def supports_adaptive_thinking?(model) do
    MapSet.member?(@adaptive_thinking_models, normalize(model))
  end

  @doc "Returns true if the model supports prompt caching."
  @spec supports_caching?(String.t()) :: boolean()
  def supports_caching?(model) do
    MapSet.member?(@caching_models, normalize(model))
  end

  @doc """
  Returns the maximum output token limit for a model.
  Respects the CLAUDE_CODE_MAX_OUTPUT_TOKENS environment variable override.
  """
  @spec max_output_tokens(String.t()) :: pos_integer()
  def max_output_tokens(model) do
    env_override = System.get_env("CLAUDE_CODE_MAX_OUTPUT_TOKENS")

    if env_override do
      case Integer.parse(env_override) do
        {n, ""} when n > 0 -> n
        _ -> model_max_output_tokens(model)
      end
    else
      model_max_output_tokens(model)
    end
  end

  @doc "Returns the context window size for a model."
  @spec context_window(String.t()) :: pos_integer()
  def context_window(model) do
    Map.get(@context_windows, normalize(model), @default_context_window)
  end

  @doc """
  Returns the maximum thinking token budget for a model.
  Never exceeds max_output_tokens - 1.
  """
  @spec max_thinking_tokens(String.t()) :: pos_integer()
  def max_thinking_tokens(model) do
    budget = Map.get(@max_thinking_tokens, normalize(model), @default_max_thinking_tokens)
    max_out = max_output_tokens(model)
    min(budget, max_out - 1)
  end

  @doc """
  Calculates USD cost for a completed API request given usage counters.
  Returns 0.0 for unknown models.
  """
  @spec calculate_cost(String.t(), ClaudeCode.Types.usage()) :: float()
  def calculate_cost(model, usage) do
    case Map.get(@costs, normalize(model)) do
      nil ->
        0.0

      rates ->
        input_cost = usage.input_tokens / 1_000_000 * rates.input
        output_cost = usage.output_tokens / 1_000_000 * rates.output

        cache_write_cost =
          Map.get(usage, :cache_creation_input_tokens, 0) / 1_000_000 * rates.cache_write

        cache_read_cost =
          Map.get(usage, :cache_read_input_tokens, 0) / 1_000_000 * rates.cache_read

        input_cost + output_cost + cache_write_cost + cache_read_cost
    end
  end

  @doc """
  Returns a map of all known models with their capabilities. Useful for
  discovery/validation.
  """
  @spec all_models() :: [map()]
  def all_models do
    [@default_opus, @default_sonnet, @default_haiku,
     @claude_3_5_sonnet, @claude_3_5_haiku, @claude_3_7_sonnet, @claude_3_opus]
    |> Enum.map(fn model ->
      %{
        id: model,
        max_output_tokens: max_output_tokens(model),
        context_window: context_window(model),
        supports_thinking: supports_thinking?(model),
        supports_adaptive_thinking: supports_adaptive_thinking?(model),
        supports_caching: supports_caching?(model)
      }
    end)
  end

  @doc """
  Normalize a model string for comparison. Strips version suffixes only when
  the base name unambiguously identifies the model family (e.g. for environment
  variable model aliases). For API calls, always use the full model string.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(model) when is_binary(model) do
    # Respect ANTHROPIC_MODEL and ANTHROPIC_SMALL_FAST_MODEL aliases
    cond do
      env = System.get_env("ANTHROPIC_MODEL") ->
        if model == env, do: model, else: model

      true ->
        model
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  @spec model_max_output_tokens(String.t()) :: pos_integer()
  defp model_max_output_tokens(model) do
    Map.get(@max_output_tokens, normalize(model), 8_192)
  end
end
