defmodule ClaudeCode.CostTracker do
  @moduledoc """
  Token cost tracking GenServer.

  Ported from:
    src/cost-tracker.ts
    src/utils/modelCost.ts

  Accumulates token usage and calculates USD cost across all API calls made
  during a session. Costs are calculated per-model using the pricing table from
  `modelCost.ts` (updated for the March 2025 model lineup).

  ## Usage

      # Record a response from the API
      ClaudeCode.CostTracker.record_usage(%{
        model: "claude-sonnet-4-6",
        input_tokens: 1500,
        output_tokens: 300,
        cache_read_input_tokens: 200,
        cache_creation_input_tokens: 100
      })

      # Query totals
      ClaudeCode.CostTracker.get_total_cost()
      # => 0.0045

      ClaudeCode.CostTracker.get_usage_summary()
      # => %{
      #      total_cost_usd: 0.0045,
      #      total_input_tokens: 1500,
      #      total_output_tokens: 300,
      #      total_cache_read_tokens: 200,
      #      total_cache_write_tokens: 100,
      #      by_model: %{"claude-sonnet-4-6" => %{...}}
      #    }

  ## Pricing

  Prices are in USD per 1,000,000 tokens (per-Mtok), matching the
  https://platform.claude.com/docs/en/about-claude/pricing page as of the
  model lineup present in `modelCost.ts`.

  | Model family           | Input | Output | Cache write | Cache read |
  |------------------------|------:|-------:|------------:|-----------:|
  | claude-3-5-haiku       |  0.80 |   4.00 |        1.00 |       0.08 |
  | claude-haiku-4-5       |  1.00 |   5.00 |        1.25 |       0.10 |
  | claude-3-5-sonnet      |  3.00 |  15.00 |        3.75 |       0.30 |
  | claude-3-7-sonnet      |  3.00 |  15.00 |        3.75 |       0.30 |
  | claude-sonnet-4        |  3.00 |  15.00 |        3.75 |       0.30 |
  | claude-sonnet-4-5      |  3.00 |  15.00 |        3.75 |       0.30 |
  | claude-sonnet-4-6      |  3.00 |  15.00 |        3.75 |       0.30 |
  | claude-opus-4          | 15.00 |  75.00 |       18.75 |       1.50 |
  | claude-opus-4-1        | 15.00 |  75.00 |       18.75 |       1.50 |
  | claude-opus-4-5        |  5.00 |  25.00 |        6.25 |       0.50 |
  | claude-opus-4-6 (std)  |  5.00 |  25.00 |        6.25 |       0.50 |
  | claude-opus-4-6 (fast) | 30.00 | 150.00 |       37.50 |       3.00 |

  Unknown models fall back to the Sonnet 4-tier pricing ($3/$15).

  ## Web search cost

  Web search requests are billed at $0.01 per request (10 req/$0.10).
  """

  use GenServer

  require Logger

  # ── Cost table ────────────────────────────────────────────────────────────

  # Per-Mtok prices in USD.
  @type model_costs :: %{
          input: float(),
          output: float(),
          cache_write: float(),
          cache_read: float(),
          web_search_per_request: float()
        }

  @cost_tier_3_15 %{
    input: 3.0,
    output: 15.0,
    cache_write: 3.75,
    cache_read: 0.3,
    web_search_per_request: 0.01
  }

  @cost_tier_15_75 %{
    input: 15.0,
    output: 75.0,
    cache_write: 18.75,
    cache_read: 1.5,
    web_search_per_request: 0.01
  }

  @cost_tier_5_25 %{
    input: 5.0,
    output: 25.0,
    cache_write: 6.25,
    cache_read: 0.5,
    web_search_per_request: 0.01
  }

  @cost_tier_30_150 %{
    input: 30.0,
    output: 150.0,
    cache_write: 37.5,
    cache_read: 3.0,
    web_search_per_request: 0.01
  }

  @cost_haiku_35 %{
    input: 0.8,
    output: 4.0,
    cache_write: 1.0,
    cache_read: 0.08,
    web_search_per_request: 0.01
  }

  @cost_haiku_45 %{
    input: 1.0,
    output: 5.0,
    cache_write: 1.25,
    cache_read: 0.1,
    web_search_per_request: 0.01
  }

  # ── Model cost table ──────────────────────────────────────────────────────
  # Maps canonical model name patterns to their cost tier.
  # Partial string matches are used (e.g. "haiku" matches any haiku variant).
  # More-specific patterns are checked before less-specific ones.

  @model_cost_table [
    # Haiku variants (most-specific first)
    {"claude-haiku-4-5", @cost_haiku_45},
    {"claude-3-5-haiku", @cost_haiku_35},
    {"claude-3-haiku", @cost_haiku_35},
    # Sonnet variants
    {"claude-sonnet-4-6", @cost_tier_3_15},
    {"claude-sonnet-4-5", @cost_tier_3_15},
    {"claude-sonnet-4", @cost_tier_3_15},
    {"claude-3-7-sonnet", @cost_tier_3_15},
    {"claude-3-5-sonnet", @cost_tier_3_15},
    {"claude-3-sonnet", @cost_tier_3_15},
    # Opus 4.1
    {"claude-opus-4-1", @cost_tier_15_75},
    # Opus 4.6 — handled dynamically for fast-mode; default tier here
    {"claude-opus-4-6", @cost_tier_5_25},
    {"claude-opus-4-5", @cost_tier_5_25},
    {"claude-opus-4", @cost_tier_15_75},
    # Legacy
    {"claude-3-opus", @cost_tier_15_75}
  ]

  # ── Usage record type ─────────────────────────────────────────────────────

  @type usage_record :: %{
          model: String.t(),
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_input_tokens: non_neg_integer(),
          cache_creation_input_tokens: non_neg_integer(),
          web_search_requests: non_neg_integer(),
          # Set to true for Opus 4.6 fast-mode responses
          fast_mode: boolean()
        }

  @type model_usage :: %{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer(),
          web_search_requests: non_neg_integer(),
          cost_usd: float()
        }

  @type usage_summary :: %{
          total_cost_usd: float(),
          total_input_tokens: non_neg_integer(),
          total_output_tokens: non_neg_integer(),
          total_cache_read_tokens: non_neg_integer(),
          total_cache_write_tokens: non_neg_integer(),
          total_web_search_requests: non_neg_integer(),
          has_unknown_model_cost: boolean(),
          by_model: %{String.t() => model_usage()}
        }

  # ── GenServer state ───────────────────────────────────────────────────────

  defmodule TrackerState do
    @moduledoc false
    defstruct total_cost_usd: 0.0,
              total_input_tokens: 0,
              total_output_tokens: 0,
              total_cache_read_tokens: 0,
              total_cache_write_tokens: 0,
              total_web_search_requests: 0,
              has_unknown_model_cost: false,
              by_model: %{}
  end

  # ── Client API ────────────────────────────────────────────────────────────

  @doc """
  Records API token usage from a single response.

  `usage` must include at least `:model` and `:input_tokens` / `:output_tokens`.
  Optional fields default to 0.

  Returns `{:ok, cost_usd}` where `cost_usd` is the cost of this single call.
  """
  @spec record_usage(usage_record() | map()) :: {:ok, float()}
  def record_usage(usage) when is_map(usage) do
    GenServer.call(__MODULE__, {:record_usage, normalize_usage(usage)})
  end

  @doc """
  Returns the total accumulated session cost in USD.
  """
  @spec get_total_cost() :: float()
  def get_total_cost do
    GenServer.call(__MODULE__, :get_total_cost)
  end

  @doc """
  Returns a full usage summary broken down by model.
  """
  @spec get_usage_summary() :: usage_summary()
  def get_usage_summary do
    GenServer.call(__MODULE__, :get_usage_summary)
  end

  @doc """
  Returns per-model usage map (`%{model_name => model_usage()}`).
  """
  @spec get_model_usage() :: %{String.t() => model_usage()}
  def get_model_usage do
    GenServer.call(__MODULE__, :get_model_usage)
  end

  @doc """
  Returns true if any call used a model whose pricing is unknown.
  """
  @spec has_unknown_model_cost?() :: boolean()
  def has_unknown_model_cost? do
    GenServer.call(__MODULE__, :has_unknown_model_cost)
  end

  @doc """
  Resets all accumulated state (for tests / new sessions).
  """
  @spec reset() :: :ok
  def reset do
    GenServer.call(__MODULE__, :reset)
  end

  @doc """
  Formats the total cost as a human-readable string, e.g. `"$0.0045"` or `"$1.23"`.
  """
  @spec format_total_cost() :: String.t()
  def format_total_cost do
    cost = get_total_cost()
    format_cost(cost)
  end

  @doc """
  Calculates the USD cost for the given usage and model without recording it.

  Useful for advisor sub-queries or speculative cost estimates.
  """
  @spec calculate_cost(String.t(), map()) :: float()
  def calculate_cost(model, usage) do
    costs = model_costs(model, Map.get(usage, :fast_mode, false))
    tokens_to_usd(costs, usage)
  end

  # ── GenServer lifecycle ───────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    {:ok, %TrackerState{}}
  end

  # ── handle_call ───────────────────────────────────────────────────────────

  @impl true
  def handle_call({:record_usage, usage}, _from, %TrackerState{} = s) do
    model = Map.get(usage, :model, "unknown")
    fast = Map.get(usage, :fast_mode, false)

    costs = model_costs(model, fast)
    cost_usd = tokens_to_usd(costs, usage)

    known = known_model?(model)

    new_state =
      s
      |> add_totals(usage, cost_usd)
      |> update_model_usage(model, usage, cost_usd)
      |> maybe_set_unknown_cost(not known)

    {:reply, {:ok, cost_usd}, new_state}
  end

  @impl true
  def handle_call(:get_total_cost, _from, %TrackerState{total_cost_usd: c} = s) do
    {:reply, c, s}
  end

  @impl true
  def handle_call(:get_usage_summary, _from, %TrackerState{} = s) do
    summary = %{
      total_cost_usd: s.total_cost_usd,
      total_input_tokens: s.total_input_tokens,
      total_output_tokens: s.total_output_tokens,
      total_cache_read_tokens: s.total_cache_read_tokens,
      total_cache_write_tokens: s.total_cache_write_tokens,
      total_web_search_requests: s.total_web_search_requests,
      has_unknown_model_cost: s.has_unknown_model_cost,
      by_model: s.by_model
    }

    {:reply, summary, s}
  end

  @impl true
  def handle_call(:get_model_usage, _from, %TrackerState{by_model: by_model} = s) do
    {:reply, by_model, s}
  end

  @impl true
  def handle_call(:has_unknown_model_cost, _from, %TrackerState{has_unknown_model_cost: v} = s) do
    {:reply, v, s}
  end

  @impl true
  def handle_call(:reset, _from, _s) do
    {:reply, :ok, %TrackerState{}}
  end

  # ── Cost calculation ──────────────────────────────────────────────────────

  @doc false
  @spec model_costs(String.t(), boolean()) :: model_costs()
  def model_costs(model, fast_mode \\ false) do
    canonical = canonicalize(model)

    # Opus 4.6 has a separate fast-mode tier
    if String.contains?(canonical, "opus-4-6") and fast_mode do
      @cost_tier_30_150
    else
      Enum.find_value(@model_cost_table, @cost_tier_3_15, fn {pattern, costs} ->
        if String.contains?(canonical, pattern), do: costs
      end)
    end
  end

  @doc false
  @spec known_model?(String.t()) :: boolean()
  def known_model?(model) do
    canonical = canonicalize(model)

    Enum.any?(@model_cost_table, fn {pattern, _} ->
      String.contains?(canonical, pattern)
    end)
  end

  # USD cost from token counts (per-Mtok pricing table).
  # Formula: (tokens / 1_000_000) * price_per_mtok
  @doc false
  @spec tokens_to_usd(model_costs(), map()) :: float()
  def tokens_to_usd(costs, usage) do
    input = Map.get(usage, :input_tokens, 0)
    output = Map.get(usage, :output_tokens, 0)
    cache_read = Map.get(usage, :cache_read_input_tokens, 0)
    cache_write = Map.get(usage, :cache_creation_input_tokens, 0)
    web_search = Map.get(usage, :web_search_requests, 0)

    input / 1_000_000 * costs.input +
      output / 1_000_000 * costs.output +
      cache_read / 1_000_000 * costs.cache_read +
      cache_write / 1_000_000 * costs.cache_write +
      web_search * costs.web_search_per_request
  end

  # ── Formatting ────────────────────────────────────────────────────────────

  @doc """
  Formats a cost float as a display string.

  Costs above $0.50 are shown to 2 decimal places; smaller costs to 4.
  Mirrors `formatCost` from cost-tracker.ts.
  """
  @spec format_cost(float()) :: String.t()
  def format_cost(cost) when cost > 0.5 do
    "$#{:erlang.float_to_binary(Float.round(cost, 2), decimals: 2)}"
  end

  def format_cost(cost) do
    "$#{:erlang.float_to_binary(Float.round(cost, 4), decimals: 4)}"
  end

  @doc """
  Returns a multi-line human-readable usage summary string, matching the
  output of `formatTotalCost()` from cost-tracker.ts.
  """
  @spec format_summary() :: String.t()
  def format_summary do
    summary = get_usage_summary()

    unknown_note =
      if summary.has_unknown_model_cost,
        do: " (costs may be inaccurate due to usage of unknown models)",
        else: ""

    cost_line = "Total cost:            #{format_cost(summary.total_cost_usd)}#{unknown_note}"

    model_lines =
      if map_size(summary.by_model) == 0 do
        "Usage:                 0 input, 0 output, 0 cache read, 0 cache write"
      else
        header = "Usage by model:"

        rows =
          summary.by_model
          |> Enum.sort_by(fn {k, _} -> k end)
          |> Enum.map(fn {model, u} ->
            web =
              if u.web_search_requests > 0,
                do: ", #{format_number(u.web_search_requests)} web search",
                else: ""

            "#{String.pad_leading(model <> ":", 21)}" <>
              "  #{format_number(u.input_tokens)} input, " <>
              "#{format_number(u.output_tokens)} output, " <>
              "#{format_number(u.cache_read_tokens)} cache read, " <>
              "#{format_number(u.cache_write_tokens)} cache write" <>
              web <>
              " (#{format_cost(u.cost_usd)})"
          end)

        Enum.join([header | rows], "\n")
      end

    "#{cost_line}\n#{model_lines}"
  end

  # ── State helpers ─────────────────────────────────────────────────────────

  defp add_totals(%TrackerState{} = s, usage, cost_usd) do
    %{
      s
      | total_cost_usd: s.total_cost_usd + cost_usd,
        total_input_tokens: s.total_input_tokens + Map.get(usage, :input_tokens, 0),
        total_output_tokens: s.total_output_tokens + Map.get(usage, :output_tokens, 0),
        total_cache_read_tokens:
          s.total_cache_read_tokens + Map.get(usage, :cache_read_input_tokens, 0),
        total_cache_write_tokens:
          s.total_cache_write_tokens + Map.get(usage, :cache_creation_input_tokens, 0),
        total_web_search_requests:
          s.total_web_search_requests + Map.get(usage, :web_search_requests, 0)
    }
  end

  defp update_model_usage(%TrackerState{by_model: by_model} = s, model, usage, cost_usd) do
    canonical = canonicalize(model)

    existing =
      Map.get(by_model, canonical, %{
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        web_search_requests: 0,
        cost_usd: 0.0
      })

    updated = %{
      input_tokens: existing.input_tokens + Map.get(usage, :input_tokens, 0),
      output_tokens: existing.output_tokens + Map.get(usage, :output_tokens, 0),
      cache_read_tokens: existing.cache_read_tokens + Map.get(usage, :cache_read_input_tokens, 0),
      cache_write_tokens:
        existing.cache_write_tokens + Map.get(usage, :cache_creation_input_tokens, 0),
      web_search_requests: existing.web_search_requests + Map.get(usage, :web_search_requests, 0),
      cost_usd: existing.cost_usd + cost_usd
    }

    %{s | by_model: Map.put(by_model, canonical, updated)}
  end

  defp maybe_set_unknown_cost(%TrackerState{has_unknown_model_cost: true} = s, _), do: s
  defp maybe_set_unknown_cost(%TrackerState{} = s, true), do: %{s | has_unknown_model_cost: true}
  defp maybe_set_unknown_cost(%TrackerState{} = s, false), do: s

  # ── Utilities ──────────────────────────────────────────────────────────────

  # Strip API version suffixes, snapshot labels, etc.
  # "claude-sonnet-4-6-20250514" → "claude-sonnet-4-6"
  defp canonicalize(model) do
    model
    |> String.downcase()
    |> String.replace(~r/-\d{8}$/, "")
    |> String.replace(~r/:.*$/, "")
  end

  # Normalises incoming usage map to atom keys with safe defaults.
  defp normalize_usage(usage) do
    %{
      model: to_string(Map.get(usage, :model, Map.get(usage, "model", "unknown"))),
      input_tokens: int_field(usage, :input_tokens, "input_tokens"),
      output_tokens: int_field(usage, :output_tokens, "output_tokens"),
      cache_read_input_tokens:
        int_field(usage, :cache_read_input_tokens, "cache_read_input_tokens"),
      cache_creation_input_tokens:
        int_field(usage, :cache_creation_input_tokens, "cache_creation_input_tokens"),
      web_search_requests: int_field(usage, :web_search_requests, "web_search_requests"),
      fast_mode: Map.get(usage, :fast_mode, Map.get(usage, "fast_mode", false))
    }
  end

  defp int_field(map, atom_key, string_key) do
    Map.get(map, atom_key, Map.get(map, string_key, 0)) |> to_integer()
  end

  defp to_integer(nil), do: 0
  defp to_integer(n) when is_integer(n), do: n
  defp to_integer(n) when is_float(n), do: trunc(n)
  defp to_integer(s) when is_binary(s), do: String.to_integer(s)

  defp format_number(n) when n >= 1_000_000 do
    "#{Float.round(n / 1_000_000, 1)}M"
  end

  defp format_number(n) when n >= 1_000 do
    "#{Float.round(n / 1_000, 1)}k"
  end

  defp format_number(n), do: Integer.to_string(n)
end
