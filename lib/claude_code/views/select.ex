defmodule ClaudeCode.Views.Select do
  @moduledoc """
  Reusable selection widget views.

  Ported from: src/components/CustomSelect/ (10 files)

  A lightweight, reusable selection list that renders a highlighted list of
  options and exposes pure functions for navigation.  Unlike `TermUI.Widget.PickList`
  (which is a full modal with its own event loop), this module is designed for
  inline use — callers manage the `%Select.State{}` struct and pass it into
  `render_select/1` on each render cycle.

  ## Usage pattern

      # 1. Define options
      options = [
        %{label: "Allow once",   value: :allow,        description: "Permit this single invocation"},
        %{label: "Allow always", value: :allow_always, description: "Add to allowed list"},
        %{label: "Deny",         value: :deny,         description: "Reject and stop"}
      ]

      # 2. Create initial state
      state = Select.new(options, selected_index: 0)

      # 3. Handle input
      state = Select.move_up(state)
      state = Select.move_down(state)
      state = Select.move_to(state, 2)

      # 4. Render
      IO.write(Select.render_select(%{state: state, columns: 80}))

      # 5. Read the confirmed value
      {:ok, value} = Select.current_value(state)

  ## Option shape

  Each option is a map with these keys:

  - `:label`       — display string (required)
  - `:value`       — the Elixir value returned on selection (required)
  - `:description` — optional short description shown to the right
  - `:disabled`    — when `true`, option is shown greyed-out and cannot be selected

  ## ANSI conventions

  - `\\e[1;32m` bold green  — selected option indicator and label
  - `\\e[2m`    dim         — unselected option labels and descriptions
  - `\\e[7m`    reverse     — keyboard shortcut character in option label (when active)
  - `\\e[31m`   red         — disabled option
  - `\\e[0m`    reset
  """

  # ---------------------------------------------------------------------------
  # ANSI helpers
  # ---------------------------------------------------------------------------

  @reset "\e[0m"
  @bold "\e[1m"
  @dim "\e[2m"
  @reverse "\e[7m"
  @green "\e[32m"
  @bold_green "\e[1;32m"
  @red "\e[31m"
  @dim_red "\e[2;31m"

  # Selection indicator characters
  @selected_bullet "◆"
  @unselected_bullet "◇"

  # ---------------------------------------------------------------------------
  # State struct
  # ---------------------------------------------------------------------------

  defstruct options: [],
            selected_index: 0,
            scroll_offset: 0,
            max_visible: nil

  @type option :: %{
          required(:label) => String.t(),
          required(:value) => term(),
          optional(:description) => String.t(),
          optional(:disabled) => boolean()
        }

  @type t :: %__MODULE__{
          options: [option()],
          selected_index: non_neg_integer(),
          scroll_offset: non_neg_integer(),
          max_visible: pos_integer() | nil
        }

  # ---------------------------------------------------------------------------
  # Construction
  # ---------------------------------------------------------------------------

  @doc """
  Creates a new `%Select.State{}` from a list of options.

  ## Options

  - `:selected_index` — initially highlighted index (default 0)
  - `:max_visible`    — maximum rows to show before scrolling (default nil = all)
  """
  @spec new([option()], keyword()) :: t()
  def new(options, opts \\ []) when is_list(options) do
    index = Keyword.get(opts, :selected_index, 0)
    max_visible = Keyword.get(opts, :max_visible)
    clamped = clamp_to_enabled(options, index, :forward)

    %__MODULE__{
      options: options,
      selected_index: clamped,
      scroll_offset: 0,
      max_visible: max_visible
    }
  end

  # ---------------------------------------------------------------------------
  # Navigation
  # ---------------------------------------------------------------------------

  @doc """
  Moves the selection up by one enabled option.

  Wraps from the first to the last enabled option.
  """
  @spec move_up(t()) :: t()
  def move_up(%__MODULE__{options: options, selected_index: idx} = state) do
    new_idx = prev_enabled_index(options, idx)
    update_scroll(%{state | selected_index: new_idx})
  end

  @doc """
  Moves the selection down by one enabled option.

  Wraps from the last to the first enabled option.
  """
  @spec move_down(t()) :: t()
  def move_down(%__MODULE__{options: options, selected_index: idx} = state) do
    new_idx = next_enabled_index(options, idx)
    update_scroll(%{state | selected_index: new_idx})
  end

  @doc """
  Moves the selection to the given absolute `index`.

  Silently clamps to the nearest enabled option when `index` points to a
  disabled option or is out of bounds.
  """
  @spec move_to(t(), non_neg_integer()) :: t()
  def move_to(%__MODULE__{options: options} = state, index) do
    safe = clamp_to_enabled(options, index, :forward)
    update_scroll(%{state | selected_index: safe})
  end

  @doc """
  Moves the selection to the first enabled option.
  """
  @spec move_first(t()) :: t()
  def move_first(%__MODULE__{options: options} = state) do
    idx = clamp_to_enabled(options, 0, :forward)
    update_scroll(%{state | selected_index: idx})
  end

  @doc """
  Moves the selection to the last enabled option.
  """
  @spec move_last(t()) :: t()
  def move_last(%__MODULE__{options: options} = state) do
    idx = clamp_to_enabled(options, length(options) - 1, :backward)
    update_scroll(%{state | selected_index: idx})
  end

  @doc """
  Returns `{:ok, value}` for the currently selected option, or
  `{:error, :no_selection}` when the list is empty.
  """
  @spec current_value(t()) :: {:ok, term()} | {:error, :no_selection}
  def current_value(%__MODULE__{options: [], selected_index: _}), do: {:error, :no_selection}

  def current_value(%__MODULE__{options: options, selected_index: idx}) do
    case Enum.at(options, idx) do
      nil -> {:error, :no_selection}
      option -> {:ok, Map.get(option, :value)}
    end
  end

  @doc """
  Returns the currently selected `option` map, or `nil` if empty.
  """
  @spec current_option(t()) :: option() | nil
  def current_option(%__MODULE__{options: [], selected_index: _}), do: nil

  def current_option(%__MODULE__{options: options, selected_index: idx}) do
    Enum.at(options, idx)
  end

  # ---------------------------------------------------------------------------
  # Rendering
  # ---------------------------------------------------------------------------

  @doc """
  Renders the selection list.

  Props:

  - `:state`          — `%Select.State{}` (required)
  - `:columns`        — terminal width for truncating descriptions (default 80)
  - `:show_shortcuts` — when `true`, highlights single-letter keyboard shortcuts
                        embedded in option labels using `[X]` convention (default false)
  - `:label`          — optional header label printed above the list

  ## Example

      iex> alias ClaudeCode.Views.Select
      iex> state = Select.new([%{label: "Yes", value: true}, %{label: "No", value: false}])
      iex> out = Select.render_select(%{state: state})
      iex> String.contains?(out, "Yes")
      true
  """
  @spec render_select(map()) :: String.t()
  def render_select(props) do
    %__MODULE__{
      options: options,
      selected_index: selected_index,
      scroll_offset: scroll_offset,
      max_visible: max_visible
    } = Map.fetch!(props, :state)

    columns = Map.get(props, :columns, 80)
    show_shortcuts = Map.get(props, :show_shortcuts, false)
    label = Map.get(props, :label)

    header = if label, do: "  #{@bold}#{label}#{@reset}\n", else: ""

    visible_count = max_visible || length(options)

    visible_options =
      options
      |> Enum.with_index()
      |> Enum.drop(scroll_offset)
      |> Enum.take(visible_count)

    rows =
      if visible_options == [] do
        "  #{@dim}(no options)#{@reset}\n"
      else
        visible_options
        |> Enum.map(fn {option, idx} ->
          render_option(%{
            option: option,
            selected: idx == selected_index,
            columns: columns,
            show_shortcuts: show_shortcuts
          })
        end)
        |> Enum.join()
      end

    scroll_hint =
      cond do
        max_visible == nil -> ""
        length(options) <= visible_count -> ""
        true -> build_scroll_hint(scroll_offset, length(options), visible_count)
      end

    header <> rows <> scroll_hint
  end

  @doc """
  Renders a single select option row.

  Props:

  - `:option`         — option map with `:label`, `:value`, `:description`, `:disabled`
  - `:selected`       — `true` when this option is currently highlighted
  - `:columns`        — terminal width (default 80)
  - `:show_shortcuts` — highlight `[X]` shortcut in label (default false)

  ## Example

      iex> alias ClaudeCode.Views.Select
      iex> out = Select.render_option(%{
      ...>   option: %{label: "Yes", value: true, description: "Confirm"},
      ...>   selected: true
      ...> })
      iex> String.contains?(out, "Yes")
      true
  """
  @spec render_option(map()) :: String.t()
  def render_option(props) do
    option = Map.fetch!(props, :option)
    selected = Map.get(props, :selected, false)
    columns = Map.get(props, :columns, 80)
    show_shortcuts = Map.get(props, :show_shortcuts, false)

    label = Map.get(option, :label, "")
    description = Map.get(option, :description, "")
    disabled = Map.get(option, :disabled, false)

    {indicator, label_style, desc_style} =
      cond do
        disabled ->
          # @red for the label text, @dim_red for the bullet indicator
          {"  #{@red}#{@unselected_bullet}#{@reset} ", @dim_red, @dim}

        selected ->
          {"#{@bold_green}#{@selected_bullet}#{@reset} ", @bold_green, @dim}

        true ->
          {"#{@dim}#{@unselected_bullet}#{@reset} ", "", @dim}
      end

    formatted_label =
      if show_shortcuts and not disabled do
        format_shortcut_label(label, selected)
      else
        "#{label_style}#{label}#{@reset}"
      end

    desc_part =
      if description != "" do
        max_desc = max(0, columns - String.length(label) - 8)
        truncated = String.slice(description, 0, max_desc)
        "  #{desc_style}#{truncated}#{@reset}"
      else
        ""
      end

    "  #{indicator}#{formatted_label}#{desc_part}\n"
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Returns the index of the next enabled option (wrapping), or the current
  # index if no other enabled option exists.
  @spec next_enabled_index([option()], non_neg_integer()) :: non_neg_integer()
  defp next_enabled_index(options, current) when options == [], do: current

  defp next_enabled_index(options, current) do
    len = length(options)
    next_candidates = Enum.map(1..(len - 1), fn offset -> rem(current + offset, len) end)

    Enum.find(next_candidates, current, fn idx ->
      option = Enum.at(options, idx)
      not Map.get(option, :disabled, false)
    end)
  end

  # Returns the index of the previous enabled option (wrapping).
  @spec prev_enabled_index([option()], non_neg_integer()) :: non_neg_integer()
  defp prev_enabled_index(options, current) when options == [], do: current

  defp prev_enabled_index(options, current) do
    len = length(options)
    prev_candidates = Enum.map(1..(len - 1), fn offset -> Integer.mod(current - offset, len) end)

    Enum.find(prev_candidates, current, fn idx ->
      option = Enum.at(options, idx)
      not Map.get(option, :disabled, false)
    end)
  end

  # Clamps an index to the nearest enabled option in `direction`.
  @spec clamp_to_enabled([option()], integer(), :forward | :backward) :: non_neg_integer()
  defp clamp_to_enabled([], _index, _dir), do: 0

  defp clamp_to_enabled(options, index, direction) do
    len = length(options)
    clamped = max(0, min(index, len - 1))

    if not Map.get(Enum.at(options, clamped) || %{}, :disabled, false) do
      clamped
    else
      case direction do
        :forward -> next_enabled_index(options, clamped)
        :backward -> prev_enabled_index(options, clamped)
      end
    end
  end

  # Adjusts `scroll_offset` to keep `selected_index` in the visible window.
  @spec update_scroll(t()) :: t()
  defp update_scroll(%{max_visible: nil} = state), do: state

  defp update_scroll(%{selected_index: idx, scroll_offset: offset, max_visible: max_vis} = state) do
    new_offset =
      cond do
        idx < offset -> idx
        idx >= offset + max_vis -> idx - max_vis + 1
        true -> offset
      end

    %{state | scroll_offset: new_offset}
  end

  # Returns a hint line showing scroll position.
  @spec build_scroll_hint(non_neg_integer(), non_neg_integer(), pos_integer()) :: String.t()
  defp build_scroll_hint(offset, total, visible) do
    shown_end = offset + visible

    if shown_end < total do
      remaining = total - shown_end
      "  #{@dim}↓#{@reset} #{@green}#{remaining} more#{@reset}\n"
    else
      ""
    end
  end

  # Formats a label that may contain a `[X]` shortcut marker.
  # The bracketed character is shown in reverse video when selected.
  @spec format_shortcut_label(String.t(), boolean()) :: String.t()
  defp format_shortcut_label(label, selected) do
    case Regex.run(~r/\[(.)\]/, label, return: :index) do
      nil ->
        if selected, do: "#{@bold_green}#{label}#{@reset}", else: label

      [{start, len} | _] ->
        shortcut_char = String.at(label, start + 1)
        before = String.slice(label, 0, start)
        after_str = String.slice(label, start + len, String.length(label))

        color = if selected, do: @bold_green, else: ""
        "#{color}#{before}#{@reset}#{@reverse}#{shortcut_char}#{@reset}#{color}#{after_str}#{@reset}"
    end
  end
end
