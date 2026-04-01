defmodule ClaudeCode.Views.Settings do
  @moduledoc """
  Settings panel UI views.

  Ported from: src/components/Settings/ (4 files)

  Renders the settings panel, individual setting rows, and an inline
  edit mode for changing a setting value. All functions return
  `TermUI.Component.RenderNode` trees suitable for composing into a larger UI.

  ## Functions

  - `render_settings_panel/1` — full settings display
  - `render_setting_item/1` — individual setting row with its current value
  - `render_setting_edit/1` — setting in edit mode with an input field
  """

  use TermUI.Component

  alias TermUI.Component.RenderNode
  alias TermUI.Renderer.Style

  # ── Types ──────────────────────────────────────────────────────────────────

  @type setting_type :: :string | :boolean | :integer | :enum | :secret

  @type setting :: %{
          key: String.t(),
          label: String.t(),
          value: term(),
          type: setting_type(),
          description: String.t() | nil,
          options: [String.t()] | nil,
          read_only: boolean()
        }

  @type settings_group :: %{
          title: String.t(),
          settings: [setting()]
        }

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_header Style.new() |> Style.fg(:bright_white) |> Style.bold()
  @style_group_title Style.new() |> Style.fg(:cyan) |> Style.bold()
  @style_key Style.new() |> Style.fg(:white)
  @style_value Style.new() |> Style.fg(:green)
  @style_value_boolean_true Style.new() |> Style.fg(:green)
  @style_value_boolean_false Style.new() |> Style.fg(:bright_black)
  @style_value_secret Style.new() |> Style.fg(:bright_black)
  @style_description Style.new() |> Style.fg(:bright_black)
  @style_border Style.new() |> Style.fg(:bright_black)
  @style_selected Style.new() |> Style.fg(:bright_white) |> Style.reverse()
  @style_edit_prompt Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_edit_value Style.new() |> Style.fg(:white)
  @style_edit_cursor Style.new() |> Style.fg(:black) |> Style.bg(:white)
  @style_hint Style.new() |> Style.fg(:bright_black) |> Style.dim()
  @style_error Style.new() |> Style.fg(:red)

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Renders the full settings panel.

  Accepts a props map with:
  - `:groups` — list of `t:settings_group/0` maps (required)
  - `:title` — panel title string (default: `"Settings"`)
  - `:selected_key` — key of the currently highlighted setting (default: `nil`)
  - `:width` — optional render width hint (default: `60`)

  ## Example

      render_settings_panel(%{
        groups: [
          %{
            title: "Model",
            settings: [
              %{key: "model", label: "Model", value: "claude-opus-4-5",
                type: :string, description: "Active model", options: nil, read_only: false}
            ]
          }
        ]
      })
  """
  @spec render_settings_panel(map()) :: RenderNode.t()
  def render_settings_panel(props) do
    groups = Map.get(props, :groups, [])
    title = Map.get(props, :title, "Settings")
    selected_key = Map.get(props, :selected_key)
    width = Map.get(props, :width, 60)
    divider = text(String.duplicate("─", width), @style_border)

    header = text(title, @style_header)

    hint =
      text(
        "↑/↓ navigate  Enter edit  Esc close",
        @style_hint
      )

    group_nodes =
      if groups == [] do
        [text("  No settings available.", @style_description)]
      else
        groups
        |> Enum.flat_map(fn group ->
          group_header = text("  " <> group.title, @style_group_title)

          rows =
            Enum.map(group.settings, fn setting ->
              render_setting_item(%{setting: setting, selected: selected_key == setting.key})
            end)

          [group_header | rows] ++ [text("", Style.new())]
        end)
      end

    stack(:vertical, [header, divider | group_nodes] ++ [divider, hint])
  end

  @doc """
  Renders one setting row with its label and current value.

  Accepts a props map with:
  - `:setting` — a `t:setting/0` map (required)
  - `:selected` — boolean, highlight this row (default: `false`)

  The value is formatted based on `:type`:
  - `:boolean` — `true` (green) / `false` (dim)
  - `:secret` — `••••••••` (dim)
  - `:enum`, `:string`, `:integer` — value as string (green)

  ## Example

      render_setting_item(%{
        setting: %{key: "vim", label: "Vim mode", value: false,
                   type: :boolean, description: nil, options: nil, read_only: false},
        selected: true
      })
  """
  @spec render_setting_item(map()) :: RenderNode.t()
  def render_setting_item(props) do
    setting = Map.fetch!(props, :setting)
    selected = Map.get(props, :selected, false)

    label_style = if selected, do: @style_selected, else: @style_key
    read_only_suffix = if setting.read_only, do: " (read-only)", else: ""
    label_text = "  " <> setting.label <> read_only_suffix

    {value_str, value_style} = format_value(setting)

    label_node = text(label_text, label_style)
    separator = text("  ", Style.new())
    value_node = text(value_str, value_style)

    description_node =
      if setting[:description] && setting.description != "" do
        text("\n    " <> setting.description, @style_description)
      else
        empty()
      end

    stack(:vertical, [
      stack(:horizontal, [label_node, separator, value_node]),
      description_node
    ])
  end

  @doc """
  Renders a setting in edit mode with an inline text input.

  Accepts a props map with:
  - `:setting` — a `t:setting/0` map (required)
  - `:current_input` — string currently in the input buffer (required)
  - `:cursor_pos` — integer cursor position within `:current_input` (default: end of input)
  - `:error` — optional validation error string (default: `nil`)

  For `:enum` type settings, renders a choice list instead of a free-text field.

  ## Example

      render_setting_edit(%{
        setting: %{key: "model", label: "Model", value: "claude-opus-4-5",
                   type: :enum, options: ["claude-opus-4-5", "claude-haiku-4-5"], ...},
        current_input: "claude-haiku-4-5",
        cursor_pos: 16,
        error: nil
      })
  """
  @spec render_setting_edit(map()) :: RenderNode.t()
  def render_setting_edit(props) do
    setting = Map.fetch!(props, :setting)
    current_input = Map.fetch!(props, :current_input)
    cursor_pos = Map.get(props, :cursor_pos, String.length(current_input))
    error = Map.get(props, :error)

    prompt =
      stack(:horizontal, [
        text("  Edit ", @style_edit_prompt),
        text(setting.label, @style_header),
        text(": ", @style_edit_prompt)
      ])

    input_node =
      if setting.type == :enum and setting[:options] do
        enum_choices(setting.options, current_input)
      else
        free_text_input(current_input, cursor_pos, setting.type)
      end

    error_node =
      if error do
        text("  Error: " <> error, @style_error)
      else
        empty()
      end

    hint =
      text(
        "  Enter confirm  Esc cancel",
        @style_hint
      )

    stack(:vertical, [prompt, input_node, error_node, text("", Style.new()), hint])
  end

  # ── TermUI.Component callback ───────────────────────────────────────────────

  @impl TermUI.Component
  def render(props, _area) do
    case Map.get(props, :view) do
      :setting_item -> render_setting_item(props)
      :setting_edit -> render_setting_edit(props)
      _ -> render_settings_panel(props)
    end
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec format_value(setting()) :: {String.t(), Style.t()}
  defp format_value(%{type: :boolean, value: true}), do: {"true", @style_value_boolean_true}
  defp format_value(%{type: :boolean, value: false}), do: {"false", @style_value_boolean_false}
  defp format_value(%{type: :secret}), do: {"••••••••", @style_value_secret}
  defp format_value(%{value: nil}), do: {"(not set)", @style_description}

  defp format_value(%{value: value}) do
    {to_string(value), @style_value}
  end

  @spec enum_choices([String.t()], String.t()) :: RenderNode.t()
  defp enum_choices(options, selected_value) do
    rows =
      Enum.map(options, fn opt ->
        if opt == selected_value do
          text("    ▶ " <> opt, @style_selected)
        else
          text("      " <> opt, @style_edit_value)
        end
      end)

    stack(:vertical, rows)
  end

  @spec free_text_input(String.t(), non_neg_integer(), setting_type()) :: RenderNode.t()
  defp free_text_input(input, cursor_pos, _type) do
    before_cursor = String.slice(input, 0, cursor_pos)
    cursor_char = String.at(input, cursor_pos) || " "
    after_cursor = String.slice(input, cursor_pos + 1, String.length(input))

    stack(:horizontal, [
      text("  > ", @style_edit_prompt),
      text(before_cursor, @style_edit_value),
      text(cursor_char, @style_edit_cursor),
      text(after_cursor, @style_edit_value)
    ])
  end
end
