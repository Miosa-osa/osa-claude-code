defmodule ClaudeCode.Features.Ultrathink do
  @moduledoc """
  Deep reasoning mode — extended thinking with a much larger token budget.

  Implements the `ULTRATHINK` feature flag from the original TypeScript source.

  ## What it does

  Ultrathink activates Claude's extended thinking with a significantly larger
  `budget_tokens` than the default.  The original implementation responds to
  the word "ultrathink" in the user's prompt and bumps the thinking budget to
  the model's maximum.

  This module provides:
  - `thinking_config/2` — build the `thinking` request parameter for a given
    depth level
  - `detect_in_prompt/1` — check whether the user's message requests ultrathink
  - `apply_if_enabled/2` — build the thinking config only when the flag is on

  ## Depth levels

  | Level | budget_tokens | Description |
  |---|---|---|
  | `:minimal` | 1,000 | Lightweight chain-of-thought |
  | `:standard` | 8,000 | Normal extended thinking (default thinking budget) |
  | `:deep` | 32,000 | Deep reasoning — 4× standard |
  | `:ultrathink` | 100,000 | Maximum budget — full ultrathink mode |

  The effort system (see `ClaudeCode.Commands.Effort`) maps to these levels:
  `low` → `:minimal`, `medium` → `:standard`, `high` → `:deep`,
  `max` → `:ultrathink`.

  ## Integration

  Call `apply_if_enabled/2` from the query engine's request builder:

      thinking = Ultrathink.apply_if_enabled(user_prompt, effort_level)
      # Returns nil (no thinking) or %{type: "enabled", budget_tokens: N}

  Then include it in the API request params:

      params = %{messages: ..., model: ..., max_tokens: ...}
      params = if thinking, do: Map.put(params, :thinking, thinking), else: params
  """

  alias ClaudeCode.Features.Flags

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type depth :: :minimal | :standard | :deep | :ultrathink

  @type thinking_config :: %{
          type: String.t(),
          budget_tokens: pos_integer()
        }

  # ---------------------------------------------------------------------------
  # Token budgets per depth level
  # ---------------------------------------------------------------------------

  # Matches Claude API limits; ultrathink uses a large-but-not-infinite budget
  # to avoid eating all output capacity on models with 8K output limits.
  @budgets %{
    minimal: 1_000,
    standard: 8_000,
    deep: 32_000,
    ultrathink: 100_000
  }

  # Prompt keywords that trigger ultrathink mode.
  @ultrathink_keywords ~w[ultrathink ultra-think ultra_think]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Build the thinking config for a given depth level.

  Returns a map suitable for the `:thinking` field of an API request.

  ## Examples

      iex> ClaudeCode.Features.Ultrathink.thinking_config(:ultrathink)
      %{type: "enabled", budget_tokens: 100_000}

      iex> ClaudeCode.Features.Ultrathink.thinking_config(:standard)
      %{type: "enabled", budget_tokens: 8_000}
  """
  @spec thinking_config(depth(), keyword()) :: thinking_config()
  def thinking_config(depth, opts \\ []) do
    budget = Keyword.get(opts, :budget_tokens) || Map.fetch!(@budgets, depth)

    %{
      type: "enabled",
      budget_tokens: budget
    }
  end

  @doc """
  Returns the token budget for the given depth level.
  """
  @spec budget_for(depth()) :: pos_integer()
  def budget_for(depth), do: Map.fetch!(@budgets, depth)

  @doc """
  Check whether the user's prompt requests ultrathink mode.

  Looks for any of the trigger keywords in a case-insensitive substring match.

  ## Examples

      iex> ClaudeCode.Features.Ultrathink.detect_in_prompt("ultrathink about this")
      true

      iex> ClaudeCode.Features.Ultrathink.detect_in_prompt("think about this")
      false
  """
  @spec detect_in_prompt(String.t()) :: boolean()
  def detect_in_prompt(prompt) when is_binary(prompt) do
    lower = String.downcase(prompt)
    Enum.any?(@ultrathink_keywords, &String.contains?(lower, &1))
  end

  @doc """
  Build the thinking config for inclusion in an API request, but only when
  the `ultrathink` feature flag is enabled.

  Returns `nil` when the flag is off, or a `thinking_config` map otherwise.

  `depth` defaults to `:ultrathink` when the prompt contains an ultrathink
  keyword, or to the `effort_depth` argument when provided.

  ## Parameters

  - `prompt` — the user's prompt text (used for keyword detection)
  - `effort_depth` — the depth level from the effort system; defaults to
    `:standard` when not provided.  Keyword detection overrides this to
    `:ultrathink`.
  - `opts` — optional `budget_tokens` override
  """
  @spec apply_if_enabled(String.t(), depth(), keyword()) :: thinking_config() | nil
  def apply_if_enabled(prompt, effort_depth \\ :standard, opts \\ []) do
    if not Flags.enabled?(:ultrathink) do
      nil
    else
      depth =
        if detect_in_prompt(prompt) do
          :ultrathink
        else
          effort_depth
        end

      thinking_config(depth, opts)
    end
  end

  @doc """
  Convert an effort-level atom to a thinking depth atom.

  Maps the effort system used by `/effort` command to ultrathink depth levels.
  Returns `:standard` for unknown effort levels.
  """
  @spec effort_to_depth(atom()) :: depth()
  def effort_to_depth(:low), do: :minimal
  def effort_to_depth(:medium), do: :standard
  def effort_to_depth(:high), do: :deep
  def effort_to_depth(:max), do: :ultrathink
  def effort_to_depth(_), do: :standard

  @doc """
  Returns the list of prompt keywords that trigger ultrathink mode.
  """
  @spec trigger_keywords() :: [String.t()]
  def trigger_keywords, do: @ultrathink_keywords

  @doc """
  Returns all depth levels and their configured token budgets.
  """
  @spec all_budgets() :: %{depth() => pos_integer()}
  def all_budgets, do: @budgets
end
