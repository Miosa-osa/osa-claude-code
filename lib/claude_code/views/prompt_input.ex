defmodule ClaudeCode.Views.PromptInput do
  @moduledoc """
  Terminal prompt input views.

  Ported from: src/components/PromptInput/ (21 files, 2,338 LOC)

  Provides pure rendering functions for the REPL prompt line and all of its
  overlay surfaces:

  - `render_prompt/1`          — single-line or multiline input display
  - `render_completions/1`     — slash-command / file / agent autocomplete popup
  - `render_history/1`         — Ctrl+R history search overlay
  - `render_paste_indicator/1` — "Paste mode" banner while pasting
  - `render_multiline/1`       — expanded multiline view (Alt+Enter / bracketed paste)

  ## State management helpers

  The section at the bottom of this module contains pure functions for the
  prompt's internal state machine.  They are the Elixir equivalents of the
  various `use*` hooks from the TypeScript source:

  - `new_input_state/1`   — initial `%InputState{}` struct
  - `apply_key/2`         — Emacs-style text editing keybindings
  - `apply_paste/2`       — insert pasted text at cursor, track paste origins
  - `apply_completion/2`  — insert a completion item into the buffer
  - `push_history/2`      — prepend current line to command history list
  - `history_prev/1`      — up-arrow: recall previous history entry
  - `history_next/1`      — down-arrow: restore next history entry
  - `begin_search/1`      — enter incremental history search (Ctrl+R)
  - `update_search/2`     — update search query and match index
  - `accept_search/1`     — accept current search match, return to normal mode

  ## InputState struct

      %ClaudeCode.Views.PromptInput.InputState{
        # Current text buffer
        value:            String.t(),
        # Cursor position in codepoints (0 = before first char)
        cursor:           non_neg_integer(),
        # Multiline expansion
        multiline:        boolean(),
        # Pasted text tracking (start_offset => length)
        pasted_contents:  %{non_neg_integer() => non_neg_integer()},
        # Command history (most recent first)
        history:          [String.t()],
        # Current index into history (-1 = current draft)
        history_index:    integer(),
        # Saved draft while browsing history
        history_draft:    String.t() | nil,
        # Incremental search
        search_active:    boolean(),
        search_query:     String.t(),
        search_match:     String.t() | nil
      }

  ## ANSI conventions

  - `\\e[2m`       — dim: secondary labels, decorations
  - `\\e[7m`       — reverse video: cursor character
  - `\\e[4m`       — underline: active search match highlight
  - `\\e[1;32m`    — bold green: current selection in completion list
  - `\\e[36m`      — cyan: search match indicator
  """

  # ---------------------------------------------------------------------------
  # ANSI helpers
  # ---------------------------------------------------------------------------

  @reset "\e[0m"
  @bold "\e[1m"
  @dim "\e[2m"
  @underline "\e[4m"
  @reverse "\e[7m"
  @green "\e[32m"
  @bold_green "\e[1;32m"
  @cyan "\e[36m"
  @yellow "\e[33m"

  # Prompt glyph — matches the TS source "❯" for the active prompt
  @prompt_glyph "❯"
  # Continuation glyph for additional lines in multiline mode
  @continuation_glyph "·"
  # Search mode prefix
  @search_glyph "?"

  # Width of the option columns in the completion popup
  @completion_col_width 40
  # How many completion rows to show before scrolling
  @completion_max_rows 8
  # Max width of the history search popup
  @history_popup_width 70

  # ---------------------------------------------------------------------------
  # InputState
  # ---------------------------------------------------------------------------

  defstruct value: "",
            cursor: 0,
            multiline: false,
            pasted_contents: %{},
            history: [],
            history_index: -1,
            history_draft: nil,
            search_active: false,
            search_query: "",
            search_match: nil

  @type t :: %__MODULE__{
          value: String.t(),
          cursor: non_neg_integer(),
          multiline: boolean(),
          pasted_contents: %{non_neg_integer() => non_neg_integer()},
          history: [String.t()],
          history_index: integer(),
          history_draft: String.t() | nil,
          search_active: boolean(),
          search_query: String.t(),
          search_match: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Public rendering API
  # ---------------------------------------------------------------------------

  @doc """
  Renders the prompt input line.

  Props:

  - `:value`       — current text value (required)
  - `:cursor`      — cursor position (required)
  - `:multiline`   — when true, shows the multiline glyph and wraps lines
  - `:focus`       — when true (default), shows cursor highlight
  - `:placeholder` — placeholder string shown when value is empty
  - `:mode`        — `:normal` (default) | `:search` | `:vim_normal` | `:vim_insert`
  - `:vim_mode`    — atom forwarded for display in vim mode indicator
  - `:columns`     — terminal width for wrapping (default 80)

  ## Example

      iex> alias ClaudeCode.Views.PromptInput
      iex> out = PromptInput.render_prompt(%{value: "hello", cursor: 5, focus: true})
      iex> String.contains?(out, "hello")
      true
  """
  @spec render_prompt(map()) :: String.t()
  def render_prompt(props) do
    value = Map.get(props, :value, "")
    cursor = Map.get(props, :cursor, String.length(value))
    focus = Map.get(props, :focus, true)
    multiline = Map.get(props, :multiline, false)
    placeholder = Map.get(props, :placeholder, "")
    mode = Map.get(props, :mode, :normal)
    columns = Map.get(props, :columns, 80)

    glyph = prompt_glyph_for_mode(mode)
    glyph_col = "#{@bold_green}#{glyph}#{@reset} "

    display_value =
      if value == "" and placeholder != "" do
        "#{@dim}#{placeholder}#{@reset}"
      else
        value
      end

    rendered_text =
      if focus and value != "" do
        render_value_with_cursor(value, cursor, columns - 4)
      else
        display_value
      end

    if multiline do
      render_multiline_prompt(glyph_col, rendered_text, columns)
    else
      "#{glyph_col}#{rendered_text}\n"
    end
  end

  @doc """
  Renders the autocomplete popup.

  Props:

  - `:items`          — list of `%{label, description, value}` maps (required)
  - `:selected_index` — zero-based index of the highlighted item (required)
  - `:scroll_offset`  — first visible item index for scrolling (default 0)
  - `:prefix`         — the text currently typed, used to highlight the matched prefix
  - `:columns`        — terminal width (default 80)

  Returns an empty string when `items` is empty.
  """
  @spec render_completions(map()) :: String.t()
  def render_completions(%{items: []}), do: ""

  def render_completions(props) do
    items = Map.get(props, :items, [])
    selected_index = Map.get(props, :selected_index, 0)
    scroll_offset = Map.get(props, :scroll_offset, 0)
    prefix = Map.get(props, :prefix, "")
    columns = Map.get(props, :columns, 80)

    visible =
      items
      |> Enum.with_index()
      |> Enum.drop(scroll_offset)
      |> Enum.take(@completion_max_rows)

    header = "#{@dim}  Completions  (↑↓ navigate, Tab/Enter accept, Esc dismiss)#{@reset}\n"

    rows =
      visible
      |> Enum.map(fn {item, idx} ->
        render_completion_row(item, idx == selected_index, prefix, columns)
      end)
      |> Enum.join()

    scroll_hint =
      if length(items) > @completion_max_rows do
        total = length(items)
        visible_end = scroll_offset + @completion_max_rows

        "#{@dim}  #{visible_end}/#{total}#{@reset}\n"
      else
        ""
      end

    header <> rows <> scroll_hint
  end

  @doc """
  Renders the Ctrl+R incremental history search overlay.

  Props:

  - `:query`   — current search string (required)
  - `:matches` — list of matching history entries (required)
  - `:index`   — selected match index (required)
  - `:columns` — terminal width (default 80)
  """
  @spec render_history(map()) :: String.t()
  def render_history(props) do
    query = Map.get(props, :query, "")
    matches = Map.get(props, :matches, [])
    index = Map.get(props, :index, 0)
    columns = Map.get(props, :columns, 80)

    header = "#{@cyan}#{@search_glyph} reverse-i-search:#{@reset} #{@underline}#{query}#{@reset}\n"

    if matches == [] do
      no_match = "  #{@dim}(no matches)#{@reset}\n"
      header <> no_match
    else
      visible_end = min(index + @completion_max_rows, length(matches))
      visible = Enum.slice(matches, index, visible_end - index)

      rows =
        visible
        |> Enum.with_index(index)
        |> Enum.map(fn {entry, i} ->
          render_history_row(entry, i == index, query, columns)
        end)
        |> Enum.join()

      count_hint =
        "  #{@dim}Match #{index + 1}/#{length(matches)} — Ctrl+R next, Ctrl+S prev, Enter accept, Esc cancel#{@reset}\n"

      header <> rows <> count_hint
    end
  end

  @doc """
  Renders the paste-mode indicator banner.

  Shown while a large bracketed-paste is being received.

  Props:

  - `:byte_count` — bytes received so far (optional)
  - `:line_count` — lines received so far (optional)
  """
  @spec render_paste_indicator(map()) :: String.t()
  def render_paste_indicator(props \\ %{}) do
    byte_count = Map.get(props, :byte_count)
    line_count = Map.get(props, :line_count)

    detail =
      cond do
        byte_count != nil and line_count != nil ->
          " #{@dim}(#{line_count} lines, #{format_bytes(byte_count)})#{@reset}"

        line_count != nil ->
          " #{@dim}(#{line_count} lines)#{@reset}"

        byte_count != nil ->
          " #{@dim}(#{format_bytes(byte_count)})#{@reset}"

        true ->
          ""
      end

    "  #{@yellow}⏎ Pasting…#{@reset}#{detail}\n"
  end

  @doc """
  Renders the expanded multiline input display.

  Shows all lines of the current multiline buffer with line numbers and
  continuation glyphs.  The cursor line is highlighted.

  Props:

  - `:value`        — full multiline text (required)
  - `:cursor`       — cursor position in codepoints (required)
  - `:columns`      — terminal width (default 80)
  - `:focus`        — show cursor highlight (default true)
  """
  @spec render_multiline(map()) :: String.t()
  def render_multiline(props) do
    value = Map.get(props, :value, "")
    cursor = Map.get(props, :cursor, 0)
    columns = Map.get(props, :columns, 80)
    focus = Map.get(props, :focus, true)

    lines = String.split(value, "\n")

    # Find which logical line the cursor sits on
    {cursor_line_idx, _cursor_col} = cursor_line_col(value, cursor)

    line_count = length(lines)
    # Gutter width scales with line count digits
    gutter_width = max(2, String.length(to_string(line_count)))

    rendered_lines =
      lines
      |> Enum.with_index()
      |> Enum.map(fn {line, idx} ->
        is_cursor_line = focus and idx == cursor_line_idx
        line_num = String.pad_leading(to_string(idx + 1), gutter_width)

        glyph =
          if idx == 0,
            do: "#{@bold_green}#{@prompt_glyph}#{@reset}",
            else: "#{@dim}#{@continuation_glyph}#{@reset}"

        line_content =
          if is_cursor_line do
            # Find cursor column within this line
            {_, col} = cursor_line_col(value, cursor)
            render_value_with_cursor(line, col, columns - gutter_width - 4)
          else
            line
          end

        line_num_str = "#{@dim}#{line_num}#{@reset}"
        "#{line_num_str} #{glyph} #{line_content}\n"
      end)

    hint = "  #{@dim}Alt+Enter to submit · Esc to collapse#{@reset}\n"
    Enum.join(rendered_lines) <> hint
  end

  # ---------------------------------------------------------------------------
  # State management helpers
  # ---------------------------------------------------------------------------

  @doc """
  Creates a new `%InputState{}` with an optional initial value and history list.

  ## Options

  - `:value`   — initial text value (default `""`)
  - `:history` — previous command history list, most-recent first (default `[]`)
  """
  @spec new_input_state(keyword()) :: t()
  def new_input_state(opts \\ []) do
    value = Keyword.get(opts, :value, "")

    %__MODULE__{
      value: value,
      cursor: String.length(value),
      history: Keyword.get(opts, :history, [])
    }
  end

  @doc """
  Applies a keypress to the input state, returning an updated `%InputState{}`.

  Implements a subset of Emacs-style editing keybindings matching the TypeScript
  `useTextInput.ts` implementation:

  | Key           | Action                              |
  |---------------|-------------------------------------|
  | printable     | Insert character at cursor          |
  | `:backspace`  | Delete character before cursor      |
  | `:delete`     | Delete character after cursor       |
  | `:left`       | Move cursor one character left      |
  | `:right`      | Move cursor one character right     |
  | `:home`       | Move cursor to start of line        |
  | `:end`        | Move cursor to end of value         |
  | `:ctrl_a`     | Move to start (Emacs)               |
  | `:ctrl_e`     | Move to end (Emacs)                 |
  | `:ctrl_k`     | Kill to end of line                 |
  | `:ctrl_u`     | Kill entire line                    |
  | `:ctrl_w`     | Delete word before cursor           |
  | `:alt_b`      | Move one word left                  |
  | `:alt_f`      | Move one word right                 |
  | `:alt_d`      | Delete word after cursor            |
  | `:up`         | History previous                    |
  | `:down`       | History next                        |
  | `:ctrl_r`     | Begin incremental history search    |
  """
  @spec apply_key(t(), atom() | String.t()) :: t()
  def apply_key(%__MODULE__{search_active: true} = state, key) do
    apply_search_key(state, key)
  end

  def apply_key(state, :up), do: history_prev(state)
  def apply_key(state, :down), do: history_next(state)
  def apply_key(state, :ctrl_r), do: begin_search(state)

  def apply_key(state, :backspace) do
    if state.cursor > 0 do
      {before, rest} = split_at(state.value, state.cursor)
      new_value = String.slice(before, 0..-2//1) <> rest
      %{state | value: new_value, cursor: state.cursor - 1}
    else
      state
    end
  end

  def apply_key(state, :delete) do
    if state.cursor < String.length(state.value) do
      {before, rest} = split_at(state.value, state.cursor)
      new_value = before <> String.slice(rest, 1..-1//1)
      %{state | value: new_value}
    else
      state
    end
  end

  def apply_key(state, :left) do
    %{state | cursor: max(0, state.cursor - 1)}
  end

  def apply_key(state, :right) do
    %{state | cursor: min(String.length(state.value), state.cursor + 1)}
  end

  def apply_key(state, key) when key in [:home, :ctrl_a] do
    %{state | cursor: 0}
  end

  def apply_key(state, key) when key in [:end, :ctrl_e] do
    %{state | cursor: String.length(state.value)}
  end

  def apply_key(state, :ctrl_k) do
    {before, _} = split_at(state.value, state.cursor)
    %{state | value: before}
  end

  def apply_key(state, :ctrl_u) do
    %{state | value: "", cursor: 0}
  end

  def apply_key(state, :ctrl_w) do
    {before, rest} = split_at(state.value, state.cursor)
    trimmed = String.trim_trailing(before)
    new_before = String.replace(trimmed, ~r/\S+$/, "")
    new_value = new_before <> rest
    %{state | value: new_value, cursor: String.length(new_before)}
  end

  def apply_key(state, :alt_b) do
    %{state | cursor: prev_word_boundary(state.value, state.cursor)}
  end

  def apply_key(state, :alt_f) do
    %{state | cursor: next_word_boundary(state.value, state.cursor)}
  end

  def apply_key(state, :alt_d) do
    {before, rest} = split_at(state.value, state.cursor)
    new_rest = String.replace(rest, ~r/^\S+\s*/, "")
    %{state | value: before <> new_rest}
  end

  def apply_key(state, char) when is_binary(char) and byte_size(char) > 0 do
    {before, rest} = split_at(state.value, state.cursor)
    new_value = before <> char <> rest
    %{state | value: new_value, cursor: state.cursor + String.length(char)}
  end

  def apply_key(state, _key), do: state

  @doc """
  Inserts pasted text at the cursor, recording the paste range in
  `pasted_contents` for later origin tracking.
  """
  @spec apply_paste(t(), String.t()) :: t()
  def apply_paste(state, text) when is_binary(text) do
    {before, rest} = split_at(state.value, state.cursor)
    paste_start = String.length(before)
    paste_len = String.length(text)
    new_value = before <> text <> rest
    new_cursor = paste_start + paste_len

    new_pasted = Map.put(state.pasted_contents, paste_start, paste_len)
    %{state | value: new_value, cursor: new_cursor, pasted_contents: new_pasted}
  end

  @doc """
  Applies a completion item to the input buffer.

  Replaces the text from `replace_from` to the current cursor with
  `item_value`, then appends a trailing space.
  """
  @spec apply_completion(t(), %{value: String.t(), replace_from: non_neg_integer()}) :: t()
  def apply_completion(state, %{value: item_value, replace_from: from}) do
    {before_from, rest} = split_at(state.value, from)
    # Drop everything from `from` up to the cursor (the partial typed prefix)
    after_cursor = rest |> String.slice((state.cursor - from)..-1//1)
    new_value = before_from <> item_value <> " " <> after_cursor
    new_cursor = String.length(before_from) + String.length(item_value) + 1
    %{state | value: new_value, cursor: new_cursor}
  end

  @doc """
  Prepends `line` to the history list (deduplicating consecutive identical entries).
  Resets the history navigation index to -1 (current draft).
  """
  @spec push_history(t(), String.t()) :: t()
  def push_history(state, line) when is_binary(line) and line != "" do
    new_history =
      case state.history do
        [^line | _] = h -> h
        h -> [line | h]
      end

    %{state | history: new_history, history_index: -1, history_draft: nil}
  end

  def push_history(state, _), do: state

  @doc """
  Navigates to the previous (older) history entry.

  Saves the current draft on first navigation so it can be restored with
  `history_next/1`.
  """
  @spec history_prev(t()) :: t()
  def history_prev(%{history: []} = state), do: state

  def history_prev(state) do
    next_idx = state.history_index + 1

    case Enum.at(state.history, next_idx) do
      nil ->
        state

      entry ->
        draft = if state.history_index == -1, do: state.value, else: state.history_draft

        %{state | value: entry, cursor: String.length(entry), history_index: next_idx, history_draft: draft}
    end
  end

  @doc """
  Navigates to the next (newer) history entry, eventually restoring the draft.
  """
  @spec history_next(t()) :: t()
  def history_next(%{history_index: -1} = state), do: state

  def history_next(state) do
    prev_idx = state.history_index - 1

    if prev_idx < 0 do
      # Restore draft
      draft = state.history_draft || ""
      %{state | value: draft, cursor: String.length(draft), history_index: -1, history_draft: nil}
    else
      case Enum.at(state.history, prev_idx) do
        nil ->
          state

        entry ->
          %{state | value: entry, cursor: String.length(entry), history_index: prev_idx}
      end
    end
  end

  @doc """
  Enters incremental history search mode.
  """
  @spec begin_search(t()) :: t()
  def begin_search(state) do
    %{state | search_active: true, search_query: "", search_match: nil}
  end

  @doc """
  Updates the search query and finds the first matching history entry.
  """
  @spec update_search(t(), String.t()) :: t()
  def update_search(state, query) do
    match = Enum.find(state.history, fn entry -> String.contains?(entry, query) end)
    %{state | search_query: query, search_match: match}
  end

  @doc """
  Accepts the current search match: copies it into the value buffer and exits
  search mode.
  """
  @spec accept_search(t()) :: t()
  def accept_search(%{search_match: nil} = state) do
    %{state | search_active: false, search_query: "", search_match: nil}
  end

  def accept_search(%{search_match: match} = state) do
    %{state | value: match, cursor: String.length(match), search_active: false, search_query: "", search_match: nil}
  end

  # ---------------------------------------------------------------------------
  # Private rendering helpers
  # ---------------------------------------------------------------------------

  @spec render_value_with_cursor(String.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  defp render_value_with_cursor(value, cursor, _max_width) do
    graphemes = String.graphemes(value)
    len = length(graphemes)
    cursor = min(cursor, len)

    {before_g, at_and_after} = Enum.split(graphemes, cursor)
    before_str = Enum.join(before_g)

    case at_and_after do
      [] ->
        # Cursor is at end — show a space in reverse video
        "#{before_str}#{@reverse} #{@reset}"

      [at | after_g] ->
        after_str = Enum.join(after_g)
        "#{before_str}#{@reverse}#{at}#{@reset}#{after_str}"
    end
  end

  @spec render_multiline_prompt(String.t(), String.t(), non_neg_integer()) :: String.t()
  defp render_multiline_prompt(glyph_col, text, columns) do
    # Wrap at columns - 4 (glyph + space = 3 chars + 1 margin)
    wrap_at = max(20, columns - 4)

    text
    |> String.split("\n")
    |> Enum.map(fn line ->
      if String.length(strip_ansi(line)) > wrap_at do
        # Hard-wrap long lines
        line |> String.graphemes() |> Enum.chunk_every(wrap_at) |> Enum.map(&Enum.join/1) |> Enum.join("\n" <> String.duplicate(" ", 4))
      else
        line
      end
    end)
    |> Enum.with_index()
    |> Enum.map(fn {line, idx} ->
      if idx == 0 do
        "#{glyph_col}#{line}\n"
      else
        "  #{@dim}#{@continuation_glyph}#{@reset} #{line}\n"
      end
    end)
    |> Enum.join()
  end

  @spec render_completion_row(map(), boolean(), String.t(), non_neg_integer()) :: String.t()
  defp render_completion_row(item, selected, prefix, columns) do
    label = Map.get(item, :label, Map.get(item, "label", ""))
    description = Map.get(item, :description, Map.get(item, "description", ""))

    max_desc = min(columns - @completion_col_width - 4, 40)

    desc_str =
      if description != "" do
        d = String.slice(description, 0, max_desc)
        "#{@dim}  #{d}#{@reset}"
      else
        ""
      end

    # Highlight the prefix portion of the label
    highlighted_label = highlight_prefix(label, prefix)

    if selected do
      "  #{@bold_green}#{@bold}#{highlighted_label}#{@reset}#{desc_str}\n"
    else
      "  #{highlighted_label}#{desc_str}\n"
    end
  end

  @spec render_history_row(String.t(), boolean(), String.t(), non_neg_integer()) :: String.t()
  defp render_history_row(entry, selected, query, columns) do
    max_len = min(columns - 4, @history_popup_width)
    display = String.slice(entry, 0, max_len)
    highlighted = highlight_substring(display, query)

    if selected do
      "  #{@bold}#{@cyan}#{highlighted}#{@reset}\n"
    else
      "  #{@green}#{highlighted}#{@reset}\n"
    end
  end

  # Applies ANSI underline to the matched prefix of a label.
  @spec highlight_prefix(String.t(), String.t()) :: String.t()
  defp highlight_prefix(label, "") , do: label

  defp highlight_prefix(label, prefix) do
    prefix_len = String.length(prefix)

    if String.starts_with?(String.downcase(label), String.downcase(prefix)) do
      matched = String.slice(label, 0, prefix_len)
      rest = String.slice(label, prefix_len..-1//1)
      "#{@underline}#{matched}#{@reset}#{rest}"
    else
      label
    end
  end

  # Applies ANSI underline to the first occurrence of `query` inside `text`.
  @spec highlight_substring(String.t(), String.t()) :: String.t()
  defp highlight_substring(text, ""), do: text

  defp highlight_substring(text, query) do
    lower_text = String.downcase(text)
    lower_query = String.downcase(query)

    case :binary.match(lower_text, lower_query) do
      :nomatch ->
        text

      {start, len} ->
        before = String.slice(text, 0, start)
        matched = String.slice(text, start, len)
        after_str = String.slice(text, (start + len)..-1//1)
        "#{before}#{@underline}#{matched}#{@reset}#{after_str}"
    end
  end

  @spec prompt_glyph_for_mode(atom()) :: String.t()
  defp prompt_glyph_for_mode(:search), do: @search_glyph
  defp prompt_glyph_for_mode(:vim_normal), do: "▌"
  defp prompt_glyph_for_mode(_), do: @prompt_glyph

  # ---------------------------------------------------------------------------
  # State machine helpers
  # ---------------------------------------------------------------------------

  @spec apply_search_key(t(), atom() | String.t()) :: t()
  defp apply_search_key(state, :escape) do
    %{state | search_active: false, search_query: "", search_match: nil}
  end

  defp apply_search_key(state, :enter), do: accept_search(state)

  defp apply_search_key(state, :ctrl_r) do
    # Cycle to next match
    query = state.search_query

    next_match =
      state.history
      |> Enum.drop_while(fn e -> e != state.search_match end)
      |> Enum.drop(1)
      |> Enum.find(fn e -> String.contains?(e, query) end)

    %{state | search_match: next_match || state.search_match}
  end

  defp apply_search_key(state, :backspace) do
    if state.search_query != "" do
      new_query = String.slice(state.search_query, 0..-2//1)
      update_search(state, new_query)
    else
      state
    end
  end

  defp apply_search_key(state, char) when is_binary(char) and byte_size(char) > 0 do
    update_search(state, state.search_query <> char)
  end

  defp apply_search_key(state, _), do: state

  # ---------------------------------------------------------------------------
  # Text/cursor utilities
  # ---------------------------------------------------------------------------

  # Splits `value` into before/after at codepoint `pos`.
  @spec split_at(String.t(), non_neg_integer()) :: {String.t(), String.t()}
  defp split_at(value, pos) do
    graphemes = String.graphemes(value)
    {before_g, after_g} = Enum.split(graphemes, pos)
    {Enum.join(before_g), Enum.join(after_g)}
  end

  # Returns the index of the previous word boundary before `cursor`.
  @spec prev_word_boundary(String.t(), non_neg_integer()) :: non_neg_integer()
  defp prev_word_boundary(value, cursor) do
    before = value |> String.graphemes() |> Enum.take(cursor) |> Enum.join()
    trimmed = String.trim_trailing(before)
    rest = String.replace(trimmed, ~r/\S+$/, "")
    String.length(rest)
  end

  # Returns the index of the next word boundary after `cursor`.
  @spec next_word_boundary(String.t(), non_neg_integer()) :: non_neg_integer()
  defp next_word_boundary(value, cursor) do
    after_cursor = value |> String.graphemes() |> Enum.drop(cursor) |> Enum.join()
    # Skip leading spaces, then skip non-spaces
    skipped =
      after_cursor
      |> String.replace(~r/^\s+/, "")
      |> String.replace(~r/^\S+/, "")

    cursor + (String.length(after_cursor) - String.length(skipped))
  end

  # Returns `{line_index, column_index}` for the given codepoint `cursor`.
  @spec cursor_line_col(String.t(), non_neg_integer()) :: {non_neg_integer(), non_neg_integer()}
  defp cursor_line_col(value, cursor) do
    before = value |> String.graphemes() |> Enum.take(cursor) |> Enum.join()
    lines = String.split(before, "\n")
    line_idx = length(lines) - 1
    col = String.length(List.last(lines))
    {line_idx, col}
  end

  # Strips ANSI escape sequences for length calculation.
  @spec strip_ansi(String.t()) :: String.t()
  defp strip_ansi(str), do: String.replace(str, ~r/\e\[[0-9;]*[a-zA-Z]/, "")

  # Formats a byte count as a human-readable string.
  @spec format_bytes(non_neg_integer()) :: String.t()
  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MB"
end
