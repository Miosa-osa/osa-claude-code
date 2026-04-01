defmodule ClaudeCode.Views.StatusBar do
  @moduledoc """
  Bottom status bar view.

  Ported from: src/components/StatusBar/ (shell/* 4 files)

  Renders the one-line status bar that appears at the bottom of the REPL.
  Shows: current model, token usage, session cost, permission mode, vim mode.

  ## Functions

  - `render_status_bar/1`      — full composed status line
  - `render_model_indicator/1` — current model name with optional fast/effort badge
  - `render_token_count/1`     — input + output token counts
  - `render_cost/1`            — formatted dollar cost
  - `render_mode_indicator/1`  — plan mode, bypass mode, vim mode badges

  All functions accept a flat props map and return a `TermUI.Component.RenderNode`.
  """

  use TermUI.Component

  alias ClaudeCode.Utils.Model.ModelStrings
  alias TermUI.Component.RenderNode
  alias TermUI.Style

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_bar Style.new() |> Style.fg(:bright_black)
  @style_model Style.new() |> Style.fg(:bright_white) |> Style.bold()
  @style_tokens Style.new() |> Style.fg(:bright_black)
  @style_cost Style.new() |> Style.fg(:bright_black)
  @style_separator Style.new() |> Style.fg(:bright_black)
  @style_mode_plan Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_mode_bypass Style.new() |> Style.fg(:red) |> Style.bold()
  @style_mode_accept_edits Style.new() |> Style.fg(:cyan) |> Style.bold()
  @style_vim_normal Style.new() |> Style.fg(:bright_green) |> Style.bold()
  @style_vim_insert Style.new() |> Style.fg(:bright_blue) |> Style.bold()
  @style_vim_visual Style.new() |> Style.fg(:bright_magenta) |> Style.bold()
  @style_fast_mode Style.new() |> Style.fg(:bright_yellow)
  @style_effort Style.new() |> Style.fg(:bright_cyan)

  @separator " | "

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Renders the full status bar line.

  Accepts a props map with:

  - `:model`            — current model ID string, e.g. `"claude-sonnet-4-6"`
  - `:fast_mode`        — boolean, show fast-mode badge (default: `false`)
  - `:effort_value`     — atom, `:low | :medium | :high | nil` (default: `nil`)
  - `:input_tokens`     — integer, total input tokens this session
  - `:output_tokens`    — integer, total output tokens this session
  - `:cost_usd`         — float, accumulated cost in USD (default: `0.0`)
  - `:permission_mode`  — atom: `:default | :plan | :accept_edits | :bypass_permissions | :dont_ask`
  - `:vim_mode`         — atom: `nil | :normal | :insert | :visual`
  - `:width`            — terminal width for truncation (default: `80`)

  ## Example

      render_status_bar(%{
        model: "claude-sonnet-4-6",
        fast_mode: false,
        effort_value: nil,
        input_tokens: 12_450,
        output_tokens: 3_200,
        cost_usd: 0.0185,
        permission_mode: :default,
        vim_mode: nil,
        width: 120
      })
  """
  @spec render_status_bar(map()) :: RenderNode.t()
  def render_status_bar(props) do
    model_node = render_model_indicator(props)
    token_node = render_token_count(props)
    cost_node = render_cost(props)
    mode_node = render_mode_indicator(props)

    sep = text(@separator, @style_separator)

    # Build the segments left-to-right; skip empty nodes
    segments =
      [model_node, sep, token_node, sep, cost_node]
      |> maybe_append_mode(mode_node)

    stack(:horizontal, segments, style: @style_bar)
  end

  @doc """
  Renders the current model indicator with optional fast/effort badges.

  Accepts a props map with:
  - `:model`        — model ID string
  - `:fast_mode`    — boolean
  - `:effort_value` — atom or nil

  ## Example

      render_model_indicator(%{model: "claude-opus-4-6", fast_mode: false})
  """
  @spec render_model_indicator(map()) :: RenderNode.t()
  def render_model_indicator(props) do
    model = Map.get(props, :model, "unknown")
    fast_mode = Map.get(props, :fast_mode, false)
    effort_value = Map.get(props, :effort_value, nil)

    short_name = ModelStrings.to_display_name(model)

    base = text(short_name, @style_model)

    badge =
      cond do
        fast_mode ->
          text(" ⚡", @style_fast_mode)

        effort_value == :high ->
          text(" ◈", @style_effort)

        effort_value == :low ->
          text(" ◇", @style_effort)

        true ->
          empty()
      end

    stack(:horizontal, [base, badge])
  end

  @doc """
  Renders the input/output token counts.

  Accepts a props map with:
  - `:input_tokens`  — non-negative integer
  - `:output_tokens` — non-negative integer

  ## Example

      render_token_count(%{input_tokens: 12_450, output_tokens: 3_200})
      # => "12.5k in / 3.2k out"
  """
  @spec render_token_count(map()) :: RenderNode.t()
  def render_token_count(props) do
    input = Map.get(props, :input_tokens, 0)
    output = Map.get(props, :output_tokens, 0)

    label = "#{format_tokens(input)} in / #{format_tokens(output)} out"
    text(label, @style_tokens)
  end

  @doc """
  Renders the formatted session cost.

  Accepts a props map with:
  - `:cost_usd` — float

  Shows `$0.0000` format with 4 decimal places.

  ## Example

      render_cost(%{cost_usd: 0.0185})
      # => "$0.0185"
  """
  @spec render_cost(map()) :: RenderNode.t()
  def render_cost(props) do
    cost = Map.get(props, :cost_usd, 0.0)
    label = "$#{:erlang.float_to_binary(cost, decimals: 4)}"
    text(label, @style_cost)
  end

  @doc """
  Renders mode indicators: plan mode, bypass permissions, accept-edits, vim mode.

  Accepts a props map with:
  - `:permission_mode` — atom (see AppState permission_mode type)
  - `:vim_mode`        — atom or nil

  Returns `empty()` when no special mode is active.

  ## Example

      render_mode_indicator(%{permission_mode: :plan, vim_mode: nil})
      # => styled "PLAN MODE" badge
  """
  @spec render_mode_indicator(map()) :: RenderNode.t()
  def render_mode_indicator(props) do
    permission_mode = Map.get(props, :permission_mode, :default)
    vim_mode = Map.get(props, :vim_mode, nil)

    mode_badge = render_permission_badge(permission_mode)
    vim_badge = render_vim_badge(vim_mode)

    case {mode_badge, vim_badge} do
      {:empty, :empty} ->
        empty()

      {:empty, vb} ->
        vb

      {mb, :empty} ->
        mb

      {mb, vb} ->
        sep = text(" ", @style_separator)
        stack(:horizontal, [mb, sep, vb])
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec render_permission_badge(atom()) :: RenderNode.t() | :empty
  defp render_permission_badge(:plan), do: text("PLAN MODE", @style_mode_plan)
  defp render_permission_badge(:bypass_permissions), do: text("BYPASS", @style_mode_bypass)
  defp render_permission_badge(:accept_edits), do: text("AUTO EDIT", @style_mode_accept_edits)
  defp render_permission_badge(_), do: :empty

  @spec render_vim_badge(atom() | nil) :: RenderNode.t() | :empty
  defp render_vim_badge(:normal), do: text("NORMAL", @style_vim_normal)
  defp render_vim_badge(:insert), do: text("INSERT", @style_vim_insert)
  defp render_vim_badge(:visual), do: text("VISUAL", @style_vim_visual)
  defp render_vim_badge(_), do: :empty

  # Formats token counts as compact human-readable strings.
  # 999 -> "999", 1500 -> "1.5k", 1_000_000 -> "1.0M"
  @spec format_tokens(non_neg_integer()) :: String.t()
  defp format_tokens(n) when n < 1_000, do: "#{n}"

  defp format_tokens(n) when n < 1_000_000 do
    k = n / 1_000.0
    "#{:erlang.float_to_binary(k, decimals: 1)}k"
  end

  defp format_tokens(n) do
    m = n / 1_000_000.0
    "#{:erlang.float_to_binary(m, decimals: 1)}M"
  end

  # Appends the mode node only when it is not the sentinel :empty atom.
  @spec maybe_append_mode([RenderNode.t()], RenderNode.t() | :empty) :: [RenderNode.t()]
  defp maybe_append_mode(nodes, :empty), do: nodes

  defp maybe_append_mode(nodes, mode_node) do
    sep = text(@separator, @style_separator)
    nodes ++ [sep, mode_node]
  end
end
