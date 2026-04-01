defmodule ClaudeCode.Utils.ModelCost do
  @moduledoc """
  Model pricing data and USD cost calculations.

  Ported from: src/utils/modelCost.ts

  ## Overview

  Provides per-model token pricing (USD per 1 million tokens) and helpers
  to compute the dollar cost of an API response.

  Prices are sourced from https://platform.claude.com/docs/en/about-claude/pricing.

  ## Key Functions

    * `get_model_costs/2` — Returns the `t:model_costs/0` struct for a model.
    * `calculate_usd_cost/2` — Calculates total USD cost from a usage map.
    * `calculate_cost_from_tokens/2` — Calculates cost from raw token counts.
    * `format_model_pricing/1` — Human-readable pricing string (e.g., "$3/$15 per Mtok").

  ## Cost Tiers

  | Tier constant          | Input | Output |
  |------------------------|------:|-------:|
  | `@cost_tier_3_15`      |   $3  |   $15  |
  | `@cost_tier_15_75`     |  $15  |   $75  |
  | `@cost_tier_5_25`      |   $5  |   $25  |
  | `@cost_tier_30_150`    |  $30  |  $150  |
  | `@cost_haiku_35`       | $0.80 |    $4  |
  | `@cost_haiku_45`       |   $1  |    $5  |
  """

  @typedoc "Per-token cost configuration (USD per 1 million tokens)."
  @type model_costs :: %{
          input_tokens: float(),
          output_tokens: float(),
          prompt_cache_write_tokens: float(),
          prompt_cache_read_tokens: float(),
          web_search_requests: float()
        }

  # ---------------------------------------------------------------------------
  # Cost tiers
  # ---------------------------------------------------------------------------

  @cost_tier_3_15 %{
    input_tokens: 3.0,
    output_tokens: 15.0,
    prompt_cache_write_tokens: 3.75,
    prompt_cache_read_tokens: 0.3,
    web_search_requests: 0.01
  }

  @cost_tier_15_75 %{
    input_tokens: 15.0,
    output_tokens: 75.0,
    prompt_cache_write_tokens: 18.75,
    prompt_cache_read_tokens: 1.5,
    web_search_requests: 0.01
  }

  @cost_tier_5_25 %{
    input_tokens: 5.0,
    output_tokens: 25.0,
    prompt_cache_write_tokens: 6.25,
    prompt_cache_read_tokens: 0.5,
    web_search_requests: 0.01
  }

  @cost_tier_30_150 %{
    input_tokens: 30.0,
    output_tokens: 150.0,
    prompt_cache_write_tokens: 37.5,
    prompt_cache_read_tokens: 3.0,
    web_search_requests: 0.01
  }

  @cost_haiku_35 %{
    input_tokens: 0.8,
    output_tokens: 4.0,
    prompt_cache_write_tokens: 1.0,
    prompt_cache_read_tokens: 0.08,
    web_search_requests: 0.01
  }

  @cost_haiku_45 %{
    input_tokens: 1.0,
    output_tokens: 5.0,
    prompt_cache_write_tokens: 1.25,
    prompt_cache_read_tokens: 0.1,
    web_search_requests: 0.01
  }

  @default_unknown_model_cost @cost_tier_5_25

  # ---------------------------------------------------------------------------
  # Model cost registry
  # ---------------------------------------------------------------------------

  # Maps lowercase model name fragments to cost tiers.
  # @[MODEL LAUNCH]: Add a pricing entry for the new model here.
  @model_cost_map [
    # Haiku 3.5
    {"claude-3-5-haiku", @cost_haiku_35},
    # Haiku 4.5
    {"claude-haiku-4-5", @cost_haiku_45},
    {"claude-haiku-4.5", @cost_haiku_45},
    # Sonnet models
    {"claude-3-5-sonnet", @cost_tier_3_15},
    {"claude-3-7-sonnet", @cost_tier_3_15},
    {"claude-sonnet-4", @cost_tier_3_15},
    {"claude-sonnet-4-5", @cost_tier_3_15},
    {"claude-sonnet-4.5", @cost_tier_3_15},
    {"claude-sonnet-4-6", @cost_tier_3_15},
    {"claude-sonnet-4.6", @cost_tier_3_15},
    # Opus 4 / 4.1
    {"claude-opus-4-0", @cost_tier_15_75},
    {"claude-opus-4.0", @cost_tier_15_75},
    {"claude-opus-4-1", @cost_tier_15_75},
    {"claude-opus-4.1", @cost_tier_15_75},
    # Opus 4.5
    {"claude-opus-4-5", @cost_tier_5_25},
    {"claude-opus-4.5", @cost_tier_5_25},
    # Opus 4.6 (special: cost depends on fast mode)
    {"claude-opus-4-6", nil},
    {"claude-opus-4.6", nil}
  ]

  @doc """
  Returns the standard cost tier constants.

  Useful for tests or ad-hoc comparisons.
  """
  @spec cost_tiers() :: map()
  def cost_tiers do
    %{
      tier_3_15: @cost_tier_3_15,
      tier_15_75: @cost_tier_15_75,
      tier_5_25: @cost_tier_5_25,
      tier_30_150: @cost_tier_30_150,
      haiku_35: @cost_haiku_35,
      haiku_45: @cost_haiku_45
    }
  end

  @doc """
  Returns the `t:model_costs/0` map for `model`.

  `usage` may contain a `:speed` key (`"fast"`) which affects Opus 4.6 pricing.

  Falls back to the default unknown-model costs when the model is not
  recognised.
  """
  @spec get_model_costs(String.t(), map()) :: model_costs()
  def get_model_costs(model, usage \\ %{}) when is_binary(model) do
    model_lc = String.downcase(model)

    entry = Enum.find(@model_cost_map, fn {fragment, _} ->
      String.contains?(model_lc, fragment)
    end)

    case entry do
      {fragment, nil} ->
        if String.contains?(fragment, "opus-4-6") or String.contains?(fragment, "opus-4.6") do
          # Opus 4.6 uses fast-mode pricing when speed == "fast"
          is_fast = Map.get(usage, :speed) == "fast" or Map.get(usage, "speed") == "fast"

          if is_fast and fast_mode_enabled?() do
            @cost_tier_30_150
          else
            @cost_tier_5_25
          end
        else
          @default_unknown_model_cost
        end

      {_fragment, costs} when is_map(costs) ->
        costs

      _ ->
        @default_unknown_model_cost
    end
  end

  @doc """
  Calculates the total USD cost for a given model and usage map.

  The `usage` map should contain integer token counts under the keys:
  `:input_tokens`, `:output_tokens`, `:cache_read_input_tokens`,
  `:cache_creation_input_tokens`, and an optional nested map
  `:server_tool_use` with `:web_search_requests`.
  """
  @spec calculate_usd_cost(String.t(), map()) :: float()
  def calculate_usd_cost(model, usage) when is_binary(model) and is_map(usage) do
    costs = get_model_costs(model, usage)
    tokens_to_usd_cost(costs, usage)
  end

  @doc """
  Calculates the USD cost from raw token counts without a full usage map.

  Useful for side-query classifiers that track token counts independently.
  """
  @spec calculate_cost_from_tokens(String.t(), map()) :: float()
  def calculate_cost_from_tokens(model, tokens) when is_binary(model) and is_map(tokens) do
    usage = %{
      input_tokens: tokens[:input_tokens] || tokens["input_tokens"] || 0,
      output_tokens: tokens[:output_tokens] || tokens["output_tokens"] || 0,
      cache_read_input_tokens: tokens[:cache_read_input_tokens] || tokens["cache_read_input_tokens"] || 0,
      cache_creation_input_tokens: tokens[:cache_creation_input_tokens] || tokens["cache_creation_input_tokens"] || 0
    }

    calculate_usd_cost(model, usage)
  end

  @doc """
  Returns a human-readable pricing string for `costs`.

  ## Examples

      iex> ClaudeCode.Utils.ModelCost.format_model_pricing(%{input_tokens: 3.0, output_tokens: 15.0, prompt_cache_write_tokens: 3.75, prompt_cache_read_tokens: 0.3, web_search_requests: 0.01})
      "$3/$15 per Mtok"
  """
  @spec format_model_pricing(model_costs()) :: String.t()
  def format_model_pricing(costs) when is_map(costs) do
    "#{format_price(costs.input_tokens)}/#{format_price(costs.output_tokens)} per Mtok"
  end

  @doc """
  Returns the formatted pricing string for a given model name, or `nil` when
  the model is not recognised.
  """
  @spec get_model_pricing_string(String.t()) :: String.t() | nil
  def get_model_pricing_string(model) when is_binary(model) do
    model_lc = String.downcase(model)

    entry = Enum.find(@model_cost_map, fn {fragment, costs} ->
      String.contains?(model_lc, fragment) and not is_nil(costs)
    end)

    case entry do
      {_, costs} when is_map(costs) -> format_model_pricing(costs)
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec tokens_to_usd_cost(model_costs(), map()) :: float()
  defp tokens_to_usd_cost(costs, usage) do
    input = (get_int(usage, :input_tokens) / 1_000_000) * costs.input_tokens
    output = (get_int(usage, :output_tokens) / 1_000_000) * costs.output_tokens

    cache_read =
      (get_int(usage, :cache_read_input_tokens) / 1_000_000) * costs.prompt_cache_read_tokens

    cache_write =
      (get_int(usage, :cache_creation_input_tokens) / 1_000_000) * costs.prompt_cache_write_tokens

    web_search_count =
      case Map.get(usage, :server_tool_use) || Map.get(usage, "server_tool_use") do
        %{web_search_requests: n} when is_integer(n) -> n
        %{"web_search_requests" => n} when is_integer(n) -> n
        _ -> 0
      end

    web_search = web_search_count * costs.web_search_requests

    input + output + cache_read + cache_write + web_search
  end

  @spec get_int(map(), atom()) :: number()
  defp get_int(map, key) do
    v = Map.get(map, key) || Map.get(map, Atom.to_string(key)) || 0
    if is_number(v), do: max(v, 0), else: 0
  end

  @spec format_price(float()) :: String.t()
  defp format_price(price) do
    if trunc(price) == price do
      "$#{trunc(price)}"
    else
      "$#{:erlang.float_to_binary(price, decimals: 2)}"
    end
  end

  @spec fast_mode_enabled?() :: boolean()
  defp fast_mode_enabled? do
    # Delegate to the fast mode utility when available
    case System.get_env("CLAUDE_CODE_FAST_MODE") do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      _ -> true
    end
  end
end
