defmodule ClaudeCode.Views.Resume do
  @moduledoc """
  Session resume picker screen.

  Ported from: src/screens/ResumeConversation.tsx

  Displays a scrollable list of previous conversation sessions that the user
  can choose to resume. Supports:

  - Filtering to the same git repo / all projects toggle
  - PR number filtering (`--filter-by-pr`)
  - Loading indicator while session logs are fetched
  - Cross-project resume warning with clipboard command
  - Keyboard navigation (up/down arrows, Enter to select, Esc/q to cancel)

  ## Entry point

  `render_session_picker/1` — renders the full picker view given a props map.

  ## State integration

  This module provides only the **render** side. The parent Elm component
  (`ClaudeCode.Views.REPL` or `ClaudeCode.Views.App`) manages the loading /
  selection state and calls `render_session_picker/1` on each render.
  """

  use TermUI.Component

  alias TermUI.Component.RenderNode
  alias TermUI.Style

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_header Style.new() |> Style.fg(:bright_white) |> Style.bold()
  @style_muted Style.new() |> Style.fg(:bright_black)
  @style_selected Style.new() |> Style.fg(:bright_cyan) |> Style.bold()
  @style_normal Style.new() |> Style.fg(:white)
  @style_date Style.new() |> Style.fg(:bright_black)
  @style_working_dir Style.new() |> Style.fg(:cyan)
  @style_pr Style.new() |> Style.fg(:bright_magenta)
  @style_warning Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_hint Style.new() |> Style.fg(:bright_black)
  @style_separator Style.new() |> Style.fg(:bright_black)
  @style_title Style.new() |> Style.fg(:bright_white)

  # Maximum number of entries to show at once without scrolling
  @visible_entries 12

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Renders the session resume picker.

  Accepts a props map with:

  - `:logs`                  — list of log option maps (session entries)
  - `:loading`               — boolean, show loading spinner
  - `:resuming`              — boolean, a resume is in progress
  - `:selected_index`        — integer, 0-based currently highlighted entry
  - `:scroll_offset`         — integer, first visible entry index
  - `:show_all_projects`     — boolean, showing all projects vs same-repo
  - `:cross_project_command` — String.t or nil, cross-project resume command
  - `:filter_by_pr`          — boolean | integer | nil
  - `:width`                 — terminal width for truncation

  ## Log option map fields

  Each log entry in `:logs` is a map with:

  - `:session_id`   — String.t
  - `:title`        — String.t | nil
  - `:working_dir`  — String.t
  - `:updated_at`   — DateTime.t or ISO8601 string
  - `:message_count`— integer
  - `:pr_number`    — integer | nil
  - `:is_sidechain` — boolean
  """
  @spec render_session_picker(map()) :: RenderNode.t()
  def render_session_picker(props) do
    cross_project_command = Map.get(props, :cross_project_command)

    if cross_project_command do
      render_cross_project_warning(cross_project_command)
    else
      render_picker(props)
    end
  end

  # ── Private: cross-project warning ────────────────────────────────────────

  @spec render_cross_project_warning(String.t()) :: RenderNode.t()
  defp render_cross_project_warning(command) do
    stack(:vertical, [
      text("Cross-project resume", @style_header),
      empty(),
      text(
        "This session is from a different project. To resume it, run:",
        @style_normal
      ),
      empty(),
      text("  #{command}", @style_working_dir),
      empty(),
      text("(Command copied to clipboard)", @style_muted),
      empty(),
      text("Press Enter or Esc to cancel", @style_hint)
    ])
  end

  # ── Private: main picker render ───────────────────────────────────────────

  @spec render_picker(map()) :: RenderNode.t()
  defp render_picker(props) do
    loading = Map.get(props, :loading, false)
    resuming = Map.get(props, :resuming, false)
    logs = Map.get(props, :logs, [])
    show_all_projects = Map.get(props, :show_all_projects, false)

    cond do
      resuming ->
        render_resuming()

      loading ->
        render_loading()

      Enum.empty?(logs) ->
        render_empty(show_all_projects)

      true ->
        render_list(props, logs)
    end
  end

  @spec render_loading() :: RenderNode.t()
  defp render_loading do
    stack(:vertical, [
      text("Loading sessions…", @style_muted)
    ])
  end

  @spec render_resuming() :: RenderNode.t()
  defp render_resuming do
    stack(:vertical, [
      text("Resuming session…", @style_muted)
    ])
  end

  @spec render_empty(boolean()) :: RenderNode.t()
  defp render_empty(show_all_projects) do
    scope = if show_all_projects, do: "all projects", else: "this project"

    stack(:vertical, [
      text("No sessions found for #{scope}.", @style_muted),
      empty(),
      text("Press Esc to go back", @style_hint)
    ])
  end

  @spec render_list(map(), [map()]) :: RenderNode.t()
  defp render_list(props, logs) do
    selected_index = Map.get(props, :selected_index, 0)
    scroll_offset = Map.get(props, :scroll_offset, 0)
    show_all_projects = Map.get(props, :show_all_projects, false)
    width = Map.get(props, :width, 80)

    # Slice the visible window
    visible = Enum.slice(logs, scroll_offset, @visible_entries)
    total = length(logs)
    visible_count = length(visible)

    scope_label = if show_all_projects, do: "All projects", else: "This project"
    toggle_hint = if show_all_projects, do: "Tab: this project", else: "Tab: all projects"

    header_row =
      stack(:horizontal, [
        text("Resume session  ", @style_header),
        text("[#{scope_label}]", @style_muted),
        text("  #{toggle_hint}", @style_hint)
      ])

    separator = text(String.duplicate("─", min(width, 80)), @style_separator)

    entry_nodes =
      visible
      |> Enum.with_index()
      |> Enum.map(fn {log, vis_idx} ->
        abs_idx = scroll_offset + vis_idx
        selected? = abs_idx == selected_index
        render_log_entry(log, selected?, width)
      end)

    scroll_indicator = render_scroll_indicator(scroll_offset, visible_count, total)

    footer = render_footer(total)

    all = [header_row, separator] ++ entry_nodes ++ [scroll_indicator, footer]

    stack(:vertical, Enum.reject(all, &is_empty_node?/1))
  end

  # ── Private: log entry row ────────────────────────────────────────────────

  @spec render_log_entry(map(), boolean(), pos_integer()) :: RenderNode.t()
  defp render_log_entry(log, selected?, width) do
    title = derive_title(log)
    working_dir = Map.get(log, :working_dir, "")
    updated_at = format_date(Map.get(log, :updated_at))
    message_count = Map.get(log, :message_count, 0)
    pr_number = Map.get(log, :pr_number)

    # Cursor glyph
    cursor = if selected?, do: "❯ ", else: "  "
    cursor_style = if selected?, do: @style_selected, else: @style_muted

    # Build title line
    title_style = if selected?, do: @style_selected, else: @style_normal
    title_max = width - 20
    short_title = truncate(title || "(no title)", title_max)

    pr_badge =
      if pr_number do
        text(" ##{pr_number}", @style_pr)
      else
        empty()
      end

    title_row =
      stack(:horizontal, [
        text(cursor, cursor_style),
        text(short_title, title_style),
        pr_badge
      ])

    # Metadata line (indented)
    dir_short = truncate(working_dir, div(width, 2))
    msg_text = "#{message_count} messages"

    meta_row =
      stack(:horizontal, [
        text("  ", @style_muted),
        text(dir_short, @style_working_dir),
        text("  ", @style_muted),
        text(msg_text, @style_muted),
        text("  ", @style_muted),
        text(updated_at, @style_date)
      ])

    stack(:vertical, [title_row, meta_row])
  end

  # ── Private: scroll indicator ─────────────────────────────────────────────

  @spec render_scroll_indicator(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          RenderNode.t()
  defp render_scroll_indicator(offset, visible_count, total) do
    if total <= @visible_entries do
      empty()
    else
      shown_end = min(offset + visible_count, total)

      text(
        "  Showing #{offset + 1}–#{shown_end} of #{total}  (↑↓ scroll)",
        @style_muted
      )
    end
  end

  # ── Private: footer ───────────────────────────────────────────────────────

  @spec render_footer(non_neg_integer()) :: RenderNode.t()
  defp render_footer(total) do
    if total == 0 do
      empty()
    else
      stack(:vertical, [
        empty(),
        text("↑↓ navigate  Enter select  Esc cancel", @style_hint)
      ])
    end
  end

  # ── Private: helpers ──────────────────────────────────────────────────────

  @spec derive_title(map()) :: String.t() | nil
  defp derive_title(log) do
    Map.get(log, :title) ||
      Map.get(log, :session_id) |> then(&if &1, do: String.slice(&1, 0, 8))
  end

  @spec format_date(term()) :: String.t()
  defp format_date(nil), do: ""
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  defp format_date(str) when is_binary(str), do: String.slice(str, 0, 16)
  defp format_date(_), do: ""

  @spec truncate(String.t(), pos_integer()) :: String.t()
  defp truncate(str, max) when byte_size(str) <= max, do: str
  defp truncate(str, max), do: String.slice(str, 0, max - 1) <> "…"

  @spec is_empty_node?(RenderNode.t()) :: boolean()
  defp is_empty_node?(%RenderNode{type: :empty}), do: true
  defp is_empty_node?(_), do: false
end
