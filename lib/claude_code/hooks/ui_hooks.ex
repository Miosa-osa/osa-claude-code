defmodule ClaudeCode.Hooks.UiHooks do
  @moduledoc """
  UI state and interaction hooks.

  Ports the following TypeScript hooks:
  - useBlink.ts — cursor blink timer
  - useMinDisplayTime.ts — minimum visible display time (throttles fast-cycling text)
  - useTimeout.ts — elapsed boolean after a delay
  - useElapsedTime.ts — elapsed milliseconds counter
  - useDoublePress.ts — double-press key detection
  - useTerminalSize.ts — terminal columns/rows
  - renderPlaceholder.ts — text input placeholder rendering
  - useArrowKeyHistory.tsx — up/down arrow command history navigation
  - useInputBuffer.ts — undo buffer for text input
  - useTextInput.ts — full text input state machine (Emacs keybindings)
  - useVimInput.ts — Vim modal input state machine
  - useSearchInput.ts — search/filter text input
  - usePasteHandler.ts — clipboard paste + image paste
  - useCopyOnSelect.ts — copy on mouse select
  - useVirtualScroll.ts — virtual scroll window for large message lists
  - useHistorySearch.ts — Ctrl+R history search (REPL)
  - useTypeahead.tsx — slash-command / file / agent typeahead
  - usePromptSuggestion.ts — AI prompt suggestion ghost text

  In Elixir:
  - Cursor blink and timeout are handled by Process.send_after/timer tracking
  - Input state machines are plain structs with pure transformation functions
  - Terminal size is read from :io.columns/:io.rows or stored in AppState
  - PubSub used for reactive updates (typeahead queries, suggestion updates)
  """

  require Logger

  # ---------------------------------------------------------------------------
  # useBlink — cursor blink state
  # ---------------------------------------------------------------------------

  @blink_interval_ms 530

  @doc """
  Returns the next blink timer reference.
  Call in GenServer handle_info({:blink, _}) to toggle blink state.

  Replaces: useBlink.ts
  """
  @spec schedule_blink() :: reference()
  def schedule_blink do
    Process.send_after(self(), :blink_tick, @blink_interval_ms)
  end

  # ---------------------------------------------------------------------------
  # useTimeout — elapsed flag after delay
  # ---------------------------------------------------------------------------

  @doc """
  Schedules a message to self after `delay_ms`.
  The caller should track the boolean flag in its own state and flip it
  to true when `{:timeout_elapsed, tag}` is received.

  Replaces: useTimeout.ts
  """
  @spec schedule_timeout(delay_ms :: non_neg_integer(), tag :: term()) :: reference()
  def schedule_timeout(delay_ms, tag \\ :default) do
    Process.send_after(self(), {:timeout_elapsed, tag}, delay_ms)
  end

  # ---------------------------------------------------------------------------
  # useElapsedTime — elapsed milliseconds
  # ---------------------------------------------------------------------------

  @elapsed_tick_ms 100

  @doc """
  Returns a reference for an elapsed-time ticker.
  On each `{:elapsed_tick, start_ms}` the caller computes:
    elapsed = System.monotonic_time(:millisecond) - start_ms

  Replaces: useElapsedTime.ts
  """
  @spec start_elapsed_timer(start_ms :: integer()) :: reference()
  def start_elapsed_timer(start_ms) do
    Process.send_after(self(), {:elapsed_tick, start_ms}, @elapsed_tick_ms)
  end

  # ---------------------------------------------------------------------------
  # useMinDisplayTime — throttle fast-cycling display values
  # ---------------------------------------------------------------------------

  @doc """
  Determines whether a new value should be displayed immediately or delayed
  to guarantee the current value stays visible for `min_ms`.

  Returns `{:show_now, value}` or `{:show_after, delay_ms, value}`.

  Replaces: useMinDisplayTime.ts
  """
  @spec min_display_time(
          value :: term(),
          last_shown_at_ms :: integer(),
          min_ms :: non_neg_integer()
        ) ::
          {:show_now, term()} | {:show_after, non_neg_integer(), term()}
  def min_display_time(value, last_shown_at_ms, min_ms) do
    elapsed = System.monotonic_time(:millisecond) - last_shown_at_ms

    if elapsed >= min_ms do
      {:show_now, value}
    else
      {:show_after, min_ms - elapsed, value}
    end
  end

  # ---------------------------------------------------------------------------
  # useDoublePress — double-key detection
  # ---------------------------------------------------------------------------

  @double_press_window_ms 500

  @type double_press_state :: %{
          last_press_at: integer() | nil,
          count: non_neg_integer()
        }

  @doc """
  Returns initial double-press state.

  Replaces: useDoublePress.ts (initial state)
  """
  @spec initial_double_press_state() :: double_press_state()
  def initial_double_press_state, do: %{last_press_at: nil, count: 0}

  @doc """
  Registers a key press and returns `{new_state, :single | :double}`.

  Replaces: useDoublePress.ts (press handler)
  """
  @spec register_press(state :: double_press_state()) ::
          {double_press_state(), :single | :double}
  def register_press(%{last_press_at: last_at} = state) do
    now = System.monotonic_time(:millisecond)
    elapsed = if last_at, do: now - last_at, else: :infinity

    if elapsed != :infinity and elapsed <= @double_press_window_ms do
      new_state = %{state | last_press_at: now, count: state.count + 1}
      {new_state, :double}
    else
      new_state = %{state | last_press_at: now, count: 1}
      {new_state, :single}
    end
  end

  # ---------------------------------------------------------------------------
  # useTerminalSize — terminal dimensions
  # ---------------------------------------------------------------------------

  @type terminal_size :: %{columns: pos_integer(), rows: pos_integer()}

  @doc """
  Returns current terminal dimensions.
  Falls back to 80x24 if the terminal reports nothing useful.

  Replaces: useTerminalSize.ts
  """
  @spec get_terminal_size() :: terminal_size()
  def get_terminal_size do
    columns =
      case :io.columns() do
        {:ok, cols} when cols > 0 -> cols
        _ -> 80
      end

    rows =
      case :io.rows() do
        {:ok, r} when r > 0 -> r
        _ -> 24
      end

    %{columns: columns, rows: rows}
  end

  # ---------------------------------------------------------------------------
  # renderPlaceholder — placeholder text rendering
  # ---------------------------------------------------------------------------

  @type placeholder_result :: %{
          rendered_placeholder: String.t() | nil,
          show_placeholder: boolean()
        }

  @doc """
  Computes rendered placeholder text for a text input field.

  Replaces: renderPlaceholder.ts
  """
  @spec render_placeholder(opts :: keyword()) :: placeholder_result()
  def render_placeholder(opts \\ []) do
    placeholder = Keyword.get(opts, :placeholder, "")
    value = Keyword.get(opts, :value, "")
    show_cursor = Keyword.get(opts, :show_cursor, false)
    focus = Keyword.get(opts, :focus, false)
    terminal_focus = Keyword.get(opts, :terminal_focus, true)
    hide_placeholder_text = Keyword.get(opts, :hide_placeholder_text, false)
    show = value == "" and placeholder != ""

    if not show do
      %{rendered_placeholder: nil, show_placeholder: false}
    else
      rendered =
        if hide_placeholder_text do
          if show_cursor and focus and terminal_focus, do: " ", else: ""
        else
          if show_cursor and focus and terminal_focus and String.length(placeholder) > 0 do
            first = String.first(placeholder)
            rest = String.slice(placeholder, 1..-1//1)
            "[#{first}]#{rest}"
          else
            placeholder
          end
        end

      %{rendered_placeholder: rendered, show_placeholder: true}
    end
  end

  # ---------------------------------------------------------------------------
  # useInputBuffer — undo buffer for text input
  # ---------------------------------------------------------------------------

  @type buffer_entry :: %{
          text: String.t(),
          cursor_offset: non_neg_integer(),
          pasted_contents: map(),
          timestamp: integer()
        }

  @type input_buffer_state :: %{
          entries: [buffer_entry()],
          current_index: integer(),
          max_size: pos_integer(),
          debounce_ms: non_neg_integer()
        }

  @doc """
  Creates an initial input buffer state.

  Replaces: useInputBuffer.ts (initial state)
  """
  @spec new_input_buffer(max_size :: pos_integer(), debounce_ms :: non_neg_integer()) ::
          input_buffer_state()
  def new_input_buffer(max_size \\ 100, debounce_ms \\ 300) do
    %{entries: [], current_index: -1, max_size: max_size, debounce_ms: debounce_ms}
  end

  @doc """
  Pushes an entry to the buffer. If the last push was within debounce_ms,
  replaces the last entry instead of creating a new one.

  Replaces: pushToBuffer() from useInputBuffer.ts
  """
  @spec push_to_buffer(
          buf :: input_buffer_state(),
          text :: String.t(),
          cursor_offset :: non_neg_integer(),
          pasted_contents :: map(),
          now_ms :: integer()
        ) :: input_buffer_state()
  def push_to_buffer(buf, text, cursor_offset, pasted_contents \\ %{}, now_ms \\ nil) do
    now = now_ms || System.monotonic_time(:millisecond)
    entry = %{text: text, cursor_offset: cursor_offset, pasted_contents: pasted_contents, timestamp: now}

    {new_entries, _} =
      case buf.entries do
        [last | rest] when now - last.timestamp < buf.debounce_ms ->
          {[entry | rest], :replaced}

        entries ->
          {[entry | entries], :appended}
      end

    trimmed = Enum.take(new_entries, buf.max_size)
    %{buf | entries: trimmed, current_index: 0}
  end

  @doc """
  Returns `{new_buf, entry | nil}` when undoing. Returns nil when no more undos.

  Replaces: undo() from useInputBuffer.ts
  """
  @spec undo_buffer(buf :: input_buffer_state()) ::
          {input_buffer_state(), buffer_entry() | nil}
  def undo_buffer(%{entries: [], current_index: -1} = buf), do: {buf, nil}

  def undo_buffer(%{entries: entries, current_index: idx} = buf) do
    next_idx = idx + 1

    case Enum.at(entries, next_idx) do
      nil ->
        {buf, nil}

      entry ->
        {%{buf | current_index: next_idx}, entry}
    end
  end

  @doc """
  Clears the undo buffer.

  Replaces: clearBuffer() from useInputBuffer.ts
  """
  @spec clear_buffer(buf :: input_buffer_state()) :: input_buffer_state()
  def clear_buffer(buf), do: %{buf | entries: [], current_index: -1}

  # ---------------------------------------------------------------------------
  # useUpdateNotification — version update banner
  # ---------------------------------------------------------------------------

  @doc """
  Returns the new semver string if `updated_version` is a new version not
  yet notified, otherwise nil.

  Replaces: useUpdateNotification.ts
  """
  @spec check_update_notification(
          updated_version :: String.t() | nil,
          initial_version :: String.t()
        ) :: String.t() | nil
  def check_update_notification(nil, _initial), do: nil

  def check_update_notification(updated_version, last_notified_semver) do
    updated_semver = to_semver(updated_version)

    if updated_semver != last_notified_semver do
      updated_semver
    else
      nil
    end
  end

  @doc """
  Extracts the MAJOR.MINOR.PATCH portion from a version string.

  Replaces: getSemverPart() from useUpdateNotification.ts
  """
  @spec to_semver(version :: String.t()) :: String.t()
  def to_semver(version) do
    case Regex.run(~r/^(\d+)\.(\d+)\.(\d+)/, version) do
      [_, major, minor, patch] -> "#{major}.#{minor}.#{patch}"
      _ -> version
    end
  end

  # ---------------------------------------------------------------------------
  # useMemoryUsage — heap monitoring
  # ---------------------------------------------------------------------------

  @high_memory_bytes 1_500 * 1024 * 1024
  @critical_memory_bytes 2_500 * 1024 * 1024

  @type memory_status :: :normal | :high | :critical

  @type memory_usage_info :: %{
          memory_used: non_neg_integer(),
          status: memory_status()
        }

  @doc """
  Returns current memory usage info. Returns nil when status is :normal to
  avoid polluting callers that only care about warnings.

  Replaces: useMemoryUsage.ts
  """
  @spec get_memory_usage() :: memory_usage_info() | nil
  def get_memory_usage do
    %{total: total} = :erlang.memory() |> Enum.into(%{})
    heap_used = total

    status =
      cond do
        heap_used >= @critical_memory_bytes -> :critical
        heap_used >= @high_memory_bytes -> :high
        true -> :normal
      end

    if status == :normal do
      nil
    else
      %{memory_used: heap_used, status: status}
    end
  end

  @memory_poll_ms 10_000

  @doc """
  Schedules the next memory poll tick.

  Replaces: useInterval in useMemoryUsage.ts
  """
  @spec schedule_memory_poll() :: reference()
  def schedule_memory_poll do
    Process.send_after(self(), :memory_poll_tick, @memory_poll_ms)
  end

  # ---------------------------------------------------------------------------
  # useVirtualScroll — virtual scroll window
  # ---------------------------------------------------------------------------

  @default_estimate 3
  @overscan_rows 80
  @cold_start_count 30

  @type virtual_scroll_state :: %{
          viewport_height: non_neg_integer(),
          scroll_top: non_neg_integer(),
          item_heights: %{non_neg_integer() => non_neg_integer()},
          total_items: non_neg_integer()
        }

  @doc """
  Computes the visible item range for virtual scrolling.

  Returns `{first_index, last_index}` (inclusive).

  Replaces: core window computation in useVirtualScroll.ts
  """
  @spec compute_visible_range(state :: virtual_scroll_state()) ::
          {non_neg_integer(), non_neg_integer()}
  def compute_visible_range(%{total_items: 0}), do: {0, 0}

  def compute_visible_range(%{
        viewport_height: 0,
        total_items: total
      }) do
    last = min(@cold_start_count - 1, total - 1)
    {0, last}
  end

  def compute_visible_range(%{
        viewport_height: vp,
        scroll_top: scroll,
        item_heights: heights,
        total_items: total
      }) do
    window_top = max(0, scroll - @overscan_rows)
    window_bottom = scroll + vp + @overscan_rows

    {first, last} =
      Enum.reduce(0..(total - 1), {nil, nil}, fn idx, {first_acc, _last_acc} ->
        row = cumulative_row(heights, idx)
        h = Map.get(heights, idx, @default_estimate)

        cond do
          row + h < window_top -> {first_acc, nil}
          row > window_bottom -> {first_acc, idx}
          is_nil(first_acc) -> {idx, idx}
          true -> {first_acc, idx}
        end
      end)

    {first || 0, last || total - 1}
  end

  defp cumulative_row(heights, idx) do
    Enum.reduce(0..(idx - 1), 0, fn i, acc ->
      acc + Map.get(heights, i, @default_estimate)
    end)
  end
end
