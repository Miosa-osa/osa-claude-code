defmodule ClaudeCode.Views.DesignSystem do
  @moduledoc """
  Reusable UI primitives for the Claude Code terminal UI.

  Ported from: src/components/design-system/ (16 files)

  This module is the single source of truth for all low-level visual components:
  borders, banners, headers, badges, dividers, progress bars, and tables.
  Import or alias this module wherever consistent UI styling is needed.

  ## Primitives

  - `render_box/2` — bordered box wrapping arbitrary content
  - `render_banner/1` — full-width notification banner
  - `render_header/1` — section header with optional subtitle
  - `render_badge/1` — inline status badge
  - `render_divider/0` — horizontal rule
  - `render_progress_bar/1` — filled progress bar
  - `render_table/1` — tabular data with headers and rows

  ## Design Tokens

  All colour and style constants are module attributes so that higher-level
  view modules can import them if needed.
  """

  use TermUI.Component

  alias TermUI.Component.RenderNode
  alias TermUI.Renderer.Style

  # ── Design tokens ──────────────────────────────────────────────────────────

  @style_muted Style.new() |> Style.fg(:bright_black)
  @style_border Style.new() |> Style.fg(:bright_black)

  # Banner variants
  @style_banner_info Style.new() |> Style.fg(:cyan)
  @style_banner_success Style.new() |> Style.fg(:green)
  @style_banner_warning Style.new() |> Style.fg(:yellow)
  @style_banner_error Style.new() |> Style.fg(:red)
  @style_banner_info_bg Style.new() |> Style.fg(:white) |> Style.bg(:blue)
  @style_banner_success_bg Style.new() |> Style.fg(:white) |> Style.bg(:green)
  @style_banner_warning_bg Style.new() |> Style.fg(:black) |> Style.bg(:yellow)
  @style_banner_error_bg Style.new() |> Style.fg(:white) |> Style.bg(:red)

  # Badge variants
  @style_badge_default Style.new() |> Style.fg(:white) |> Style.bg(:bright_black)
  @style_badge_success Style.new() |> Style.fg(:black) |> Style.bg(:green)
  @style_badge_warning Style.new() |> Style.fg(:black) |> Style.bg(:yellow)
  @style_badge_error Style.new() |> Style.fg(:white) |> Style.bg(:red)
  @style_badge_info Style.new() |> Style.fg(:white) |> Style.bg(:blue)

  # Header
  @style_header_title Style.new() |> Style.fg(:bright_white) |> Style.bold()
  @style_header_subtitle Style.new() |> Style.fg(:bright_black)

  # Table
  @style_table_header Style.new() |> Style.fg(:cyan) |> Style.bold() |> Style.underline()
  @style_table_cell Style.new() |> Style.fg(:white)
  @style_table_row_alt Style.new() |> Style.fg(:bright_white)

  # Progress bar
  @style_progress_filled Style.new() |> Style.fg(:green)
  @style_progress_empty Style.new() |> Style.fg(:bright_black)
  @style_progress_label Style.new() |> Style.fg(:white)

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Renders a bordered box wrapping arbitrary content nodes.

  Accepts a list of `RenderNode` children and an optional keyword list:
  - `:title` — string shown in the top border (default: `nil`)
  - `:padding` — integer inner padding chars on each side (default: `1`)
  - `:width` — explicit width override (default: `:auto`)
  - `:style` — extra `Style.t()` applied to the box border (default: border style)

  Box-drawing uses single-line Unicode: `┌─┐│└┘`.

  ## Example

      render_box([text("Hello")], title: "Welcome", padding: 1)
  """
  @spec render_box([RenderNode.t()], keyword()) :: RenderNode.t()
  def render_box(children, opts \\ []) do
    title = Keyword.get(opts, :title)
    padding = Keyword.get(opts, :padding, 1)
    width = Keyword.get(opts, :width, 40)
    border_style = Keyword.get(opts, :style, @style_border)

    pad = String.duplicate(" ", padding)
    inner_width = width - 2

    top_line =
      if title do
        title_str = " " <> title <> " "
        remaining = max(inner_width - String.length(title_str), 0)
        left_dashes = String.duplicate("─", div(remaining, 2))
        right_dashes = String.duplicate("─", remaining - div(remaining, 2))
        "┌" <> left_dashes <> title_str <> right_dashes <> "┐"
      else
        "┌" <> String.duplicate("─", inner_width) <> "┐"
      end

    bottom_line = "└" <> String.duplicate("─", inner_width) <> "┘"

    padded_children =
      Enum.map(children, fn child ->
        stack(:horizontal, [text("│" <> pad, border_style), child, text(pad <> "│", border_style)])
      end)

    stack(:vertical, [
      text(top_line, border_style)
      | padded_children ++ [text(bottom_line, border_style)]
    ])
  end

  @doc """
  Renders a full-width notification banner.

  Accepts a props map with:
  - `:message` — string banner text (required)
  - `:variant` — `:info` | `:success` | `:warning` | `:error` (default: `:info`)
  - `:icon` — optional icon prefix string (default depends on variant)
  - `:dismissible` — boolean, show dismiss hint (default: `false`)

  ## Example

      render_banner(%{message: "File saved successfully.", variant: :success})
  """
  @spec render_banner(map()) :: RenderNode.t()
  def render_banner(props) do
    message = Map.fetch!(props, :message)
    variant = Map.get(props, :variant, :info)
    icon = Map.get(props, :icon, default_banner_icon(variant))
    dismissible = Map.get(props, :dismissible, false)

    {fg_style, bg_style} = banner_styles(variant)

    prefix = text(" " <> icon <> " ", bg_style)
    body = text(message <> " ", bg_style)

    dismiss_node =
      if dismissible do
        text(" [Esc] ", fg_style)
      else
        empty()
      end

    stack(:horizontal, [prefix, body, dismiss_node])
  end

  @doc """
  Renders a section header.

  Accepts a props map with:
  - `:title` — string (required)
  - `:subtitle` — optional secondary string (default: `nil`)
  - `:divider` — boolean, show a divider line below (default: `true`)
  - `:width` — divider width (default: `60`)

  ## Example

      render_header(%{title: "Model Settings", subtitle: "claude-opus-4-5"})
  """
  @spec render_header(map()) :: RenderNode.t()
  def render_header(props) do
    title = Map.fetch!(props, :title)
    subtitle = Map.get(props, :subtitle)
    show_divider = Map.get(props, :divider, true)
    width = Map.get(props, :width, 60)

    title_node = text(title, @style_header_title)

    subtitle_node =
      if subtitle do
        text("  " <> subtitle, @style_header_subtitle)
      else
        empty()
      end

    title_row = stack(:horizontal, [title_node, subtitle_node])

    divider_node =
      if show_divider do
        render_divider(width: width)
      else
        empty()
      end

    stack(:vertical, [title_row, divider_node])
  end

  @doc """
  Renders an inline status badge.

  Accepts a props map with:
  - `:label` — string badge text (required)
  - `:variant` — `:default` | `:success` | `:warning` | `:error` | `:info`
    (default: `:default`)

  Badges are surrounded by a single space on each side for visual separation.

  ## Example

      render_badge(%{label: "CONNECTED", variant: :success})
  """
  @spec render_badge(map()) :: RenderNode.t()
  def render_badge(props) do
    label = Map.fetch!(props, :label)
    variant = Map.get(props, :variant, :default)
    style = badge_style(variant)
    text(" " <> label <> " ", style)
  end

  @doc """
  Renders a horizontal divider line.

  Accepts an optional keyword list:
  - `:width` — line width in characters (default: `60`)
  - `:char` — character used to draw the line (default: `"─"`)
  - `:style` — `Style.t()` (default: muted border style)

  ## Example

      render_divider()
      render_divider(width: 80, char: "=")
  """
  @spec render_divider(keyword()) :: RenderNode.t()
  def render_divider(opts \\ []) do
    width = Keyword.get(opts, :width, 60)
    char = Keyword.get(opts, :char, "─")
    style = Keyword.get(opts, :style, @style_border)
    text(String.duplicate(char, width), style)
  end

  @doc """
  Renders a progress bar.

  Accepts a props map with:
  - `:value` — float 0.0–1.0 representing completion (required)
  - `:width` — bar width in characters (default: `40`)
  - `:label` — optional label shown after the bar (default: `nil`)
  - `:show_percent` — boolean, append percentage text (default: `true`)
  - `:filled_char` — character for the filled portion (default: `"█"`)
  - `:empty_char` — character for the empty portion (default: `"░"`)

  ## Example

      render_progress_bar(%{value: 0.65, width: 30, label: "Indexing"})
  """
  @spec render_progress_bar(map()) :: RenderNode.t()
  def render_progress_bar(props) do
    value = Map.fetch!(props, :value)
    bar_width = Map.get(props, :width, 40)
    label = Map.get(props, :label)
    show_percent = Map.get(props, :show_percent, true)
    filled_char = Map.get(props, :filled_char, "█")
    empty_char = Map.get(props, :empty_char, "░")

    clamped = value |> max(0.0) |> min(1.0)
    filled_count = round(clamped * bar_width)
    empty_count = bar_width - filled_count

    filled_node = text(String.duplicate(filled_char, filled_count), @style_progress_filled)
    empty_node = text(String.duplicate(empty_char, empty_count), @style_progress_empty)

    percent_node =
      if show_percent do
        pct = round(clamped * 100)
        text(" #{pct}%", @style_progress_label)
      else
        empty()
      end

    label_node =
      if label do
        text(" " <> label, @style_progress_label)
      else
        empty()
      end

    stack(:horizontal, [filled_node, empty_node, percent_node, label_node])
  end

  @doc """
  Renders a table with column headers and data rows.

  Accepts a props map with:
  - `:columns` — list of `%{key: atom(), label: string(), width: integer()}` (required)
  - `:rows` — list of maps keyed by column `:key` (required)
  - `:show_header` — boolean (default: `true`)
  - `:row_separator` — boolean, draw a line between rows (default: `false`)

  Column widths control left-padding; overflow is not wrapped (caller should
  pre-truncate values).

  ## Example

      render_table(%{
        columns: [
          %{key: :name, label: "Name", width: 20},
          %{key: :status, label: "Status", width: 12}
        ],
        rows: [
          %{name: "filesystem", status: "connected"},
          %{name: "github", status: "failed"}
        ]
      })
  """
  @spec render_table(map()) :: RenderNode.t()
  def render_table(props) do
    columns = Map.fetch!(props, :columns)
    rows = Map.get(props, :rows, [])
    show_header = Map.get(props, :show_header, true)
    row_separator = Map.get(props, :row_separator, false)

    header_nodes =
      if show_header do
        cells = Enum.map(columns, fn col -> table_cell(col.label, col.width, @style_table_header) end)
        divider = render_divider(width: total_table_width(columns))
        [stack(:horizontal, cells), divider]
      else
        []
      end

    row_nodes =
      rows
      |> Enum.with_index()
      |> Enum.flat_map(fn {row, idx} ->
        row_style = if rem(idx, 2) == 0, do: @style_table_cell, else: @style_table_row_alt

        cells =
          Enum.map(columns, fn col ->
            value = Map.get(row, col.key, "")
            table_cell(to_string(value), col.width, row_style)
          end)

        row_node = stack(:horizontal, cells)

        if row_separator and idx < length(rows) - 1 do
          [row_node, render_divider(width: total_table_width(columns), char: "·")]
        else
          [row_node]
        end
      end)

    empty_node =
      if rows == [] do
        [text("  (no data)", @style_muted)]
      else
        []
      end

    stack(:vertical, header_nodes ++ row_nodes ++ empty_node)
  end

  # ── TermUI.Component callback ───────────────────────────────────────────────

  @impl TermUI.Component
  def render(props, _area) do
    case Map.get(props, :view) do
      :box -> render_box(Map.get(props, :children, []), Map.get(props, :opts, []))
      :banner -> render_banner(props)
      :header -> render_header(props)
      :badge -> render_badge(props)
      :divider -> render_divider(Map.to_list(props))
      :progress_bar -> render_progress_bar(props)
      :table -> render_table(props)
      _ -> render_header(props)
    end
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec default_banner_icon(atom()) :: String.t()
  defp default_banner_icon(:info), do: "ℹ"
  defp default_banner_icon(:success), do: "✓"
  defp default_banner_icon(:warning), do: "⚠"
  defp default_banner_icon(:error), do: "✗"
  defp default_banner_icon(_), do: "·"

  @spec banner_styles(atom()) :: {Style.t(), Style.t()}
  defp banner_styles(:info), do: {@style_banner_info, @style_banner_info_bg}
  defp banner_styles(:success), do: {@style_banner_success, @style_banner_success_bg}
  defp banner_styles(:warning), do: {@style_banner_warning, @style_banner_warning_bg}
  defp banner_styles(:error), do: {@style_banner_error, @style_banner_error_bg}
  defp banner_styles(_), do: {@style_banner_info, @style_banner_info_bg}

  @spec badge_style(atom()) :: Style.t()
  defp badge_style(:success), do: @style_badge_success
  defp badge_style(:warning), do: @style_badge_warning
  defp badge_style(:error), do: @style_badge_error
  defp badge_style(:info), do: @style_badge_info
  defp badge_style(_), do: @style_badge_default

  @spec table_cell(String.t(), non_neg_integer(), Style.t()) :: RenderNode.t()
  defp table_cell(content, width, style) do
    padded =
      content
      |> String.slice(0, width)
      |> String.pad_trailing(width)

    text(padded <> "  ", style)
  end

  @spec total_table_width([map()]) :: non_neg_integer()
  defp total_table_width(columns) do
    Enum.reduce(columns, 0, fn col, acc -> acc + col.width + 2 end)
  end
end
