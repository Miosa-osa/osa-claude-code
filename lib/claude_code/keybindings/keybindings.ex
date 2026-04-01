defmodule ClaudeCode.Keybindings do
  @moduledoc """
  Keybinding system for Claude Code.

  Provides:
  - Default keybinding definitions (all contexts)
  - User keybinding loader from ~/.claude/keybindings.json
  - Keybinding resolver (key combo -> action)
  - Keybinding validator
  - Chord binding support (multi-key sequences)
  - Reserved-shortcut detection

  ## Architecture

  A "binding" maps a `Chord` (one or more `Keystroke`s) to an action atom or
  nil (unbound). Bindings are scoped to a context atom, e.g. `:global`,
  `:chat`. The resolver walks bindings in order; later entries win (user
  overrides default).

  ## Chord resolution state machine

  1. `resolve_key/4` — single-keystroke bindings, no state
  2. `resolve_key_with_chord_state/5` — maintains a `pending` list for
     multi-key sequences like `ctrl+x ctrl+k`

  ## Contexts

      :global | :chat | :autocomplete | :confirmation | :help |
      :transcript | :history_search | :task | :theme_picker |
      :settings | :tabs | :attachments | :footer | :message_selector |
      :diff_dialog | :model_picker | :select | :plugin

  ## Actions

  Action atoms mirror the TypeScript string literals (colon replaced with
  underscore prefix per namespace): `:app_interrupt`, `:chat_submit`, etc.
  See `@actions` below for the full list.

  ## User config

  `~/.claude/keybindings.json` format:

      {
        "bindings": [
          {
            "context": "Chat",
            "bindings": { "ctrl+k": "chat:submit", "escape": null }
          }
        ]
      }

  `null` unbinds a default shortcut.
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type modifier_set :: %{
          ctrl: boolean(),
          alt: boolean(),
          shift: boolean(),
          meta: boolean(),
          super: boolean()
        }

  @type keystroke :: %{
          key: String.t(),
          ctrl: boolean(),
          alt: boolean(),
          shift: boolean(),
          meta: boolean(),
          super: boolean()
        }

  @type chord :: [keystroke()]

  @type context_name ::
          :global
          | :chat
          | :autocomplete
          | :confirmation
          | :help
          | :transcript
          | :history_search
          | :task
          | :theme_picker
          | :settings
          | :tabs
          | :attachments
          | :footer
          | :message_selector
          | :diff_dialog
          | :model_picker
          | :select
          | :plugin

  @type action :: atom() | {:command, String.t()} | nil

  @type parsed_binding :: %{
          chord: chord(),
          action: action(),
          context: context_name()
        }

  @type resolve_result ::
          {:match, String.t()}
          | :none
          | :unbound

  @type chord_resolve_result ::
          {:match, String.t()}
          | :none
          | :unbound
          | {:chord_started, [keystroke()]}
          | :chord_cancelled

  @type warning_type ::
          :parse_error
          | :duplicate
          | :reserved
          | :invalid_context
          | :invalid_action

  @type warning_severity :: :error | :warning

  @type keybinding_warning :: %{
          type: warning_type(),
          severity: warning_severity(),
          message: String.t(),
          key: String.t() | nil,
          context: String.t() | nil,
          action: String.t() | nil,
          suggestion: String.t() | nil
        }

  @type load_result :: %{
          bindings: [parsed_binding()],
          warnings: [keybinding_warning()]
        }

  # ---------------------------------------------------------------------------
  # Constants
  # ---------------------------------------------------------------------------

  @contexts [
    :global,
    :chat,
    :autocomplete,
    :confirmation,
    :help,
    :transcript,
    :history_search,
    :task,
    :theme_picker,
    :settings,
    :tabs,
    :attachments,
    :footer,
    :message_selector,
    :diff_dialog,
    :model_picker,
    :select,
    :plugin
  ]

  @context_descriptions %{
    global: "Active everywhere, regardless of focus",
    chat: "When the chat input is focused",
    autocomplete: "When autocomplete menu is visible",
    confirmation: "When a confirmation/permission dialog is shown",
    help: "When the help overlay is open",
    transcript: "When viewing the transcript",
    history_search: "When searching command history (ctrl+r)",
    task: "When a task/agent is running in the foreground",
    theme_picker: "When the theme picker is open",
    settings: "When the settings menu is open",
    tabs: "When tab navigation is active",
    attachments: "When navigating image attachments in a select dialog",
    footer: "When footer indicators are focused",
    message_selector: "When the message selector (rewind) is open",
    diff_dialog: "When the diff dialog is open",
    model_picker: "When the model picker is open",
    select: "When a select/list component is focused",
    plugin: "When the plugin dialog is open"
  }

  @context_string_map %{
    "Global" => :global,
    "Chat" => :chat,
    "Autocomplete" => :autocomplete,
    "Confirmation" => :confirmation,
    "Help" => :help,
    "Transcript" => :transcript,
    "HistorySearch" => :history_search,
    "Task" => :task,
    "ThemePicker" => :theme_picker,
    "Settings" => :settings,
    "Tabs" => :tabs,
    "Attachments" => :attachments,
    "Footer" => :footer,
    "MessageSelector" => :message_selector,
    "DiffDialog" => :diff_dialog,
    "ModelPicker" => :model_picker,
    "Select" => :select,
    "Plugin" => :plugin
  }

  # Shortcuts that cannot be rebound — hardcoded in Claude Code
  @non_rebindable [
    %{key: "ctrl+c", reason: "Cannot be rebound - used for interrupt/exit (hardcoded)", severity: :error},
    %{key: "ctrl+d", reason: "Cannot be rebound - used for exit (hardcoded)", severity: :error},
    %{key: "ctrl+m", reason: "Cannot be rebound - identical to Enter in terminals (both send CR)", severity: :error}
  ]

  # Terminal control shortcuts intercepted by terminal/OS
  @terminal_reserved [
    %{key: "ctrl+z", reason: "Unix process suspend (SIGTSTP)", severity: :warning},
    %{key: "ctrl+\\", reason: "Terminal quit signal (SIGQUIT)", severity: :error}
  ]

  # macOS-specific system shortcuts
  @macos_reserved [
    %{key: "cmd+c", reason: "macOS system copy", severity: :error},
    %{key: "cmd+v", reason: "macOS system paste", severity: :error},
    %{key: "cmd+x", reason: "macOS system cut", severity: :error},
    %{key: "cmd+q", reason: "macOS quit application", severity: :error},
    %{key: "cmd+w", reason: "macOS close window/tab", severity: :error},
    %{key: "cmd+tab", reason: "macOS app switcher", severity: :error},
    %{key: "cmd+space", reason: "macOS Spotlight", severity: :error}
  ]

  # ---------------------------------------------------------------------------
  # Default bindings
  # ---------------------------------------------------------------------------

  # Image paste shortcut is platform-specific.
  # Windows uses alt+v (ctrl+v is system paste); all other platforms use ctrl+v.
  defp image_paste_key do
    case :os.type() do
      {:win32, _} -> "alt+v"
      _ -> "ctrl+v"
    end
  end

  # Shift+Tab may fail on Windows Terminal without VT mode. In that case use meta+m.
  # For simplicity in Elixir we always use shift+tab except on Windows.
  defp mode_cycle_key do
    case :os.type() do
      {:win32, _} -> "meta+m"
      _ -> "shift+tab"
    end
  end

  @doc """
  Returns the complete list of default keybinding blocks.

  Each block is `%{context: context_name(), bindings: map()}` where the
  bindings map has string keystroke patterns as keys and action atoms (or nil
  for unbind) as values.
  """
  @spec default_bindings() :: [map()]
  def default_bindings do
    mode_cycle = mode_cycle_key()
    image_paste = image_paste_key()

    [
      %{
        context: :global,
        bindings: %{
          # ctrl+c / ctrl+d have special double-press time logic; they are
          # defined here so the resolver can find them but cannot be rebound.
          "ctrl+c" => :app_interrupt,
          "ctrl+d" => :app_exit,
          "ctrl+l" => :app_redraw,
          "ctrl+t" => :app_toggle_todos,
          "ctrl+o" => :app_toggle_transcript,
          "ctrl+shift+o" => :app_toggle_teammate_preview,
          "ctrl+r" => :history_search
        }
      },
      %{
        context: :chat,
        bindings: %{
          "escape" => :chat_cancel,
          "ctrl+x ctrl+k" => :chat_kill_agents,
          mode_cycle => :chat_cycle_mode,
          "meta+p" => :chat_model_picker,
          "meta+o" => :chat_fast_mode,
          "meta+t" => :chat_thinking_toggle,
          "enter" => :chat_submit,
          "up" => :history_previous,
          "down" => :history_next,
          # Undo - two bindings for legacy vs kitty protocol terminals
          "ctrl+_" => :chat_undo,
          "ctrl+shift+-" => :chat_undo,
          # ctrl+x ctrl+e is readline's native edit-and-execute binding
          "ctrl+x ctrl+e" => :chat_external_editor,
          "ctrl+g" => :chat_external_editor,
          "ctrl+s" => :chat_stash,
          image_paste => :chat_image_paste
        }
      },
      %{
        context: :autocomplete,
        bindings: %{
          "tab" => :autocomplete_accept,
          "escape" => :autocomplete_dismiss,
          "up" => :autocomplete_previous,
          "down" => :autocomplete_next
        }
      },
      %{
        context: :settings,
        bindings: %{
          "escape" => :confirm_no,
          "up" => :select_previous,
          "down" => :select_next,
          "k" => :select_previous,
          "j" => :select_next,
          "ctrl+p" => :select_previous,
          "ctrl+n" => :select_next,
          "space" => :select_accept,
          "enter" => :settings_close,
          "/" => :settings_search,
          "r" => :settings_retry
        }
      },
      %{
        context: :confirmation,
        bindings: %{
          "y" => :confirm_yes,
          "n" => :confirm_no,
          "enter" => :confirm_yes,
          "escape" => :confirm_no,
          "up" => :confirm_previous,
          "down" => :confirm_next,
          "tab" => :confirm_next_field,
          "space" => :confirm_toggle,
          "shift+tab" => :confirm_cycle_mode,
          "ctrl+e" => :confirm_toggle_explanation,
          "ctrl+d" => :permission_toggle_debug
        }
      },
      %{
        context: :tabs,
        bindings: %{
          "tab" => :tabs_next,
          "shift+tab" => :tabs_previous,
          "right" => :tabs_next,
          "left" => :tabs_previous
        }
      },
      %{
        context: :transcript,
        bindings: %{
          "ctrl+e" => :transcript_toggle_show_all,
          "ctrl+c" => :transcript_exit,
          "escape" => :transcript_exit,
          "q" => :transcript_exit
        }
      },
      %{
        context: :history_search,
        bindings: %{
          "ctrl+r" => :history_search_next,
          "escape" => :history_search_accept,
          "tab" => :history_search_accept,
          "ctrl+c" => :history_search_cancel,
          "enter" => :history_search_execute
        }
      },
      %{
        context: :task,
        bindings: %{
          "ctrl+b" => :task_background
        }
      },
      %{
        context: :theme_picker,
        bindings: %{
          "ctrl+t" => :theme_toggle_syntax_highlighting
        }
      },
      %{
        context: :scroll,
        bindings: %{
          "pageup" => :scroll_page_up,
          "pagedown" => :scroll_page_down,
          "wheelup" => :scroll_line_up,
          "wheeldown" => :scroll_line_down,
          "ctrl+home" => :scroll_top,
          "ctrl+end" => :scroll_bottom,
          "ctrl+shift+c" => :selection_copy,
          "cmd+c" => :selection_copy
        }
      },
      %{
        context: :help,
        bindings: %{
          "escape" => :help_dismiss
        }
      },
      %{
        context: :attachments,
        bindings: %{
          "right" => :attachments_next,
          "left" => :attachments_previous,
          "backspace" => :attachments_remove,
          "delete" => :attachments_remove,
          "down" => :attachments_exit,
          "escape" => :attachments_exit
        }
      },
      %{
        context: :footer,
        bindings: %{
          "up" => :footer_up,
          "ctrl+p" => :footer_up,
          "down" => :footer_down,
          "ctrl+n" => :footer_down,
          "right" => :footer_next,
          "left" => :footer_previous,
          "enter" => :footer_open_selected,
          "escape" => :footer_clear_selection
        }
      },
      %{
        context: :message_selector,
        bindings: %{
          "up" => :message_selector_up,
          "down" => :message_selector_down,
          "k" => :message_selector_up,
          "j" => :message_selector_down,
          "ctrl+p" => :message_selector_up,
          "ctrl+n" => :message_selector_down,
          "ctrl+up" => :message_selector_top,
          "shift+up" => :message_selector_top,
          "meta+up" => :message_selector_top,
          "shift+k" => :message_selector_top,
          "ctrl+down" => :message_selector_bottom,
          "shift+down" => :message_selector_bottom,
          "meta+down" => :message_selector_bottom,
          "shift+j" => :message_selector_bottom,
          "enter" => :message_selector_select
        }
      },
      %{
        context: :diff_dialog,
        bindings: %{
          "escape" => :diff_dismiss,
          "left" => :diff_previous_source,
          "right" => :diff_next_source,
          "up" => :diff_previous_file,
          "down" => :diff_next_file,
          "enter" => :diff_view_details
        }
      },
      %{
        context: :model_picker,
        bindings: %{
          "left" => :model_picker_decrease_effort,
          "right" => :model_picker_increase_effort
        }
      },
      %{
        context: :select,
        bindings: %{
          "up" => :select_previous,
          "down" => :select_next,
          "j" => :select_next,
          "k" => :select_previous,
          "ctrl+n" => :select_next,
          "ctrl+p" => :select_previous,
          "enter" => :select_accept,
          "escape" => :select_cancel
        }
      },
      %{
        context: :plugin,
        bindings: %{
          "space" => :plugin_toggle,
          "i" => :plugin_install
        }
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # Keystroke parsing
  # ---------------------------------------------------------------------------

  @doc """
  Parse a keystroke string like `"ctrl+shift+k"` into a `t:keystroke/0`.

  Supports modifier aliases:
  - `ctrl` / `control`
  - `alt` / `opt` / `option` / `meta`
  - `shift`
  - `cmd` / `command` / `super` / `win`

  Key name normalisation:
  - `esc` -> `"escape"`
  - `return` -> `"enter"`
  - `space` -> `" "` (single space)
  - Arrow glyphs -> `"up"` / `"down"` / `"left"` / `"right"`
  """
  @spec parse_keystroke(String.t()) :: keystroke()
  def parse_keystroke(input) do
    parts = String.split(input, "+")

    Enum.reduce(parts, new_keystroke(), fn part, ks ->
      lower = String.downcase(part)

      case lower do
        "ctrl" -> %{ks | ctrl: true}
        "control" -> %{ks | ctrl: true}
        "alt" -> %{ks | alt: true}
        "opt" -> %{ks | alt: true}
        "option" -> %{ks | alt: true}
        "shift" -> %{ks | shift: true}
        "meta" -> %{ks | meta: true}
        "cmd" -> %{ks | super: true}
        "command" -> %{ks | super: true}
        "super" -> %{ks | super: true}
        "win" -> %{ks | super: true}
        "esc" -> %{ks | key: "escape"}
        "return" -> %{ks | key: "enter"}
        "space" -> %{ks | key: " "}
        "↑" -> %{ks | key: "up"}
        "↓" -> %{ks | key: "down"}
        "←" -> %{ks | key: "left"}
        "→" -> %{ks | key: "right"}
        _ -> %{ks | key: lower}
      end
    end)
  end

  defp new_keystroke do
    %{key: "", ctrl: false, alt: false, shift: false, meta: false, super: false}
  end

  @doc """
  Parse a chord string like `"ctrl+k ctrl+s"` into a list of `t:keystroke/0`.

  A lone space character `" "` is treated as the space key binding, not a
  separator.
  """
  @spec parse_chord(String.t()) :: chord()
  def parse_chord(" "), do: [parse_keystroke("space")]

  def parse_chord(input) do
    input
    |> String.trim()
    |> String.split(~r/\s+/)
    |> Enum.map(&parse_keystroke/1)
  end

  @doc """
  Convert a `t:keystroke/0` to its canonical string representation.
  """
  @spec keystroke_to_string(keystroke()) :: String.t()
  def keystroke_to_string(ks) do
    parts =
      []
      |> maybe_push(ks.ctrl, "ctrl")
      |> maybe_push(ks.alt, "alt")
      |> maybe_push(ks.shift, "shift")
      |> maybe_push(ks.meta, "meta")
      |> maybe_push(ks.super, "cmd")
      |> List.insert_at(-1, key_to_display_name(ks.key))

    Enum.join(parts, "+")
  end

  @doc """
  Convert a `t:keystroke/0` to a platform-appropriate display string.

  On macOS, `alt`/`meta` display as `"opt"`. On all other platforms they
  display as `"alt"`. `super` displays as `"cmd"` on macOS, `"super"`
  elsewhere.
  """
  @spec keystroke_to_display_string(keystroke(), :macos | :windows | :linux) :: String.t()
  def keystroke_to_display_string(ks, platform \\ :linux) do
    alt_label = if platform == :macos, do: "opt", else: "alt"
    super_label = if platform == :macos, do: "cmd", else: "super"

    parts =
      []
      |> maybe_push(ks.ctrl, "ctrl")
      |> maybe_push(ks.alt || ks.meta, alt_label)
      |> maybe_push(ks.shift, "shift")
      |> maybe_push(ks.super, super_label)
      |> List.insert_at(-1, key_to_display_name(ks.key))

    Enum.join(parts, "+")
  end

  defp maybe_push(list, true, value), do: list ++ [value]
  defp maybe_push(list, false, _value), do: list

  defp key_to_display_name(key) do
    case key do
      "escape" -> "Esc"
      " " -> "Space"
      "tab" -> "tab"
      "enter" -> "Enter"
      "backspace" -> "Backspace"
      "delete" -> "Delete"
      "up" -> "↑"
      "down" -> "↓"
      "left" -> "←"
      "right" -> "→"
      "pageup" -> "PageUp"
      "pagedown" -> "PageDown"
      "home" -> "Home"
      "end" -> "End"
      other -> other
    end
  end

  @doc "Convert a chord to its canonical display string."
  @spec chord_to_string(chord()) :: String.t()
  def chord_to_string(chord), do: chord |> Enum.map(&keystroke_to_string/1) |> Enum.join(" ")

  @doc "Convert a chord to a platform-appropriate display string."
  @spec chord_to_display_string(chord(), :macos | :windows | :linux) :: String.t()
  def chord_to_display_string(chord, platform \\ :linux) do
    chord |> Enum.map(&keystroke_to_display_string(&1, platform)) |> Enum.join(" ")
  end

  # ---------------------------------------------------------------------------
  # Binding block parsing
  # ---------------------------------------------------------------------------

  @doc """
  Parse a list of keybinding blocks into a flat list of `t:parsed_binding/0`.
  """
  @spec parse_bindings([map()]) :: [parsed_binding()]
  def parse_bindings(blocks) do
    Enum.flat_map(blocks, fn block ->
      Enum.map(block.bindings, fn {key_str, action} ->
        %{
          chord: parse_chord(key_str),
          action: action,
          context: block.context
        }
      end)
    end)
  end

  # ---------------------------------------------------------------------------
  # Resolver
  # ---------------------------------------------------------------------------

  @doc """
  Resolve a single-keystroke key event to an action.

  `input` is the raw character string. `key` is a map of modifier booleans
  with optional `escape`, `return`, `tab`, `backspace`, `delete`,
  `up_arrow`, `down_arrow`, `left_arrow`, `right_arrow`, `page_up`,
  `page_down`, `wheel_up`, `wheel_down`, `home`, `end`, plus `ctrl`,
  `shift`, `meta`, `super`.

  Returns:
  - `{:match, action_string}` when a binding matches
  - `:none` when no binding matches
  - `:unbound` when a binding explicitly unbinds the key (`nil` action)
  """
  @spec resolve_key(String.t(), map(), [context_name()], [parsed_binding()]) :: resolve_result()
  def resolve_key(input, key, active_contexts, bindings) do
    ctx_set = MapSet.new(active_contexts)

    match =
      bindings
      |> Enum.filter(fn b ->
        length(b.chord) == 1 and MapSet.member?(ctx_set, b.context)
      end)
      |> Enum.filter(fn b ->
        matches_binding?(input, key, b)
      end)
      |> List.last()

    case match do
      nil -> :none
      %{action: nil} -> :unbound
      %{action: action} -> {:match, action_to_string(action)}
    end
  end

  @doc """
  Resolve a key with chord state support (multi-keystroke sequences).

  `pending` is the list of keystrokes already accumulated for the current
  chord, or `nil` if not in a chord.

  Returns:
  - `{:match, action_string}` — chord complete and matched
  - `:none` — no match (or beginning of nothing)
  - `:unbound` — explicitly unbound
  - `{:chord_started, pending_keystrokes}` — first key of a multi-key chord
  - `:chord_cancelled` — chord was cancelled (escape, or dead end)
  """
  @spec resolve_key_with_chord_state(
          String.t(),
          map(),
          [context_name()],
          [parsed_binding()],
          [keystroke()] | nil
        ) :: chord_resolve_result()
  def resolve_key_with_chord_state(input, key, active_contexts, bindings, pending) do
    # Escape always cancels a pending chord
    if Map.get(key, :escape, false) and pending != nil do
      :chord_cancelled
    else
      current_ks = build_keystroke(input, key)

      case current_ks do
        nil ->
          if pending != nil, do: :chord_cancelled, else: :none

        ks ->
          test_chord = (pending || []) ++ [ks]
          ctx_set = MapSet.new(active_contexts)
          context_bindings = Enum.filter(bindings, fn b -> MapSet.member?(ctx_set, b.context) end)

          # Collect longer-chord winners (last binding for each chord key wins,
          # so a null override properly shadows the default it unbinds)
          chord_winners =
            context_bindings
            |> Enum.filter(fn b ->
              length(b.chord) > length(test_chord) and
                chord_prefix_matches?(test_chord, b)
            end)
            |> Enum.reduce(%{}, fn b, acc ->
              Map.put(acc, chord_to_string(b.chord), b.action)
            end)

          has_longer_chords =
            Enum.any?(chord_winners, fn {_k, action} -> action != nil end)

          if has_longer_chords do
            {:chord_started, test_chord}
          else
            exact_match =
              context_bindings
              |> Enum.filter(fn b -> chord_exactly_matches?(test_chord, b) end)
              |> List.last()

            case exact_match do
              nil ->
                if pending != nil, do: :chord_cancelled, else: :none

              %{action: nil} ->
                :unbound

              %{action: action} ->
                {:match, action_to_string(action)}
            end
          end
      end
    end
  end

  @doc """
  Get display text for an action in a given context.

  Searches bindings in reverse so user overrides take precedence.
  Returns `nil` if the action is not bound in that context.
  """
  @spec get_binding_display_text(atom() | String.t(), context_name(), [parsed_binding()]) ::
          String.t() | nil
  def get_binding_display_text(action, context, bindings) do
    binding =
      bindings
      |> Enum.reverse()
      |> Enum.find(fn b ->
        b.action == action and b.context == context
      end)

    case binding do
      nil -> nil
      b -> chord_to_string(b.chord)
    end
  end

  # ---------------------------------------------------------------------------
  # Keystroke matching helpers
  # ---------------------------------------------------------------------------

  defp get_key_name(input, key) do
    cond do
      Map.get(key, :escape, false) -> "escape"
      Map.get(key, :return, false) -> "enter"
      Map.get(key, :tab, false) -> "tab"
      Map.get(key, :backspace, false) -> "backspace"
      Map.get(key, :delete, false) -> "delete"
      Map.get(key, :up_arrow, false) -> "up"
      Map.get(key, :down_arrow, false) -> "down"
      Map.get(key, :left_arrow, false) -> "left"
      Map.get(key, :right_arrow, false) -> "right"
      Map.get(key, :page_up, false) -> "pageup"
      Map.get(key, :page_down, false) -> "pagedown"
      Map.get(key, :wheel_up, false) -> "wheelup"
      Map.get(key, :wheel_down, false) -> "wheeldown"
      Map.get(key, :home, false) -> "home"
      Map.get(key, :end, false) -> "end"
      byte_size(input) == 1 -> String.downcase(input)
      true -> nil
    end
  end

  defp modifiers_match?(key, target) do
    ink_ctrl = Map.get(key, :ctrl, false)
    ink_shift = Map.get(key, :shift, false)
    ink_meta = Map.get(key, :meta, false)
    ink_super = Map.get(key, :super, false)

    target_needs_meta = target.alt or target.meta

    ink_ctrl == target.ctrl and
      ink_shift == target.shift and
      ink_meta == target_needs_meta and
      ink_super == target.super
  end

  defp matches_keystroke?(input, key, target) do
    key_name = get_key_name(input, key)
    if key_name != target.key do
      false
    else
      if Map.get(key, :escape, false) do
        # QUIRK: Ink sets key.meta=true when escape is pressed. Ignore that meta
        # for the escape key itself or plain "escape" bindings never match.
        modifiers_match?(%{key | meta: false}, target)
      else
        modifiers_match?(key, target)
      end
    end
  end

  defp matches_binding?(input, key, binding) do
    length(binding.chord) == 1 and
      matches_keystroke?(input, key, hd(binding.chord))
  end

  defp build_keystroke(input, key) do
    key_name = get_key_name(input, key)

    if key_name == nil do
      nil
    else
      effective_meta = if Map.get(key, :escape, false), do: false, else: Map.get(key, :meta, false)

      %{
        key: key_name,
        ctrl: Map.get(key, :ctrl, false),
        alt: effective_meta,
        shift: Map.get(key, :shift, false),
        meta: effective_meta,
        super: Map.get(key, :super, false)
      }
    end
  end

  defp keystrokes_equal?(a, b) do
    a.key == b.key and
      a.ctrl == b.ctrl and
      a.shift == b.shift and
      (a.alt or a.meta) == (b.alt or b.meta) and
      a.super == b.super
  end

  defp chord_prefix_matches?(prefix, binding) do
    prefix_len = length(prefix)
    binding_len = length(binding.chord)

    prefix_len < binding_len and
      prefix
      |> Enum.zip(binding.chord)
      |> Enum.all?(fn {a, b} -> keystrokes_equal?(a, b) end)
  end

  defp chord_exactly_matches?(chord, binding) do
    length(chord) == length(binding.chord) and
      chord
      |> Enum.zip(binding.chord)
      |> Enum.all?(fn {a, b} -> keystrokes_equal?(a, b) end)
  end

  defp action_to_string(action) when is_atom(action) do
    action |> Atom.to_string() |> String.replace("_", ":", global: false)
  end

  defp action_to_string({:command, cmd}), do: "command:#{cmd}"
  defp action_to_string(other) when is_binary(other), do: other

  # ---------------------------------------------------------------------------
  # User keybinding loader
  # ---------------------------------------------------------------------------

  @doc """
  Returns the path to the user keybindings file.

  Reads `CLAUDE_HOME` environment variable; defaults to `~/.claude`.
  """
  @spec keybindings_path() :: String.t()
  def keybindings_path do
    home =
      System.get_env("CLAUDE_HOME") ||
        Path.join(System.user_home!(), ".claude")

    Path.join(home, "keybindings.json")
  end

  @doc """
  Load and parse keybindings from the user config file.

  Returns default bindings merged with user bindings (user bindings appended
  last, so they win on last-match-wins resolution). Includes validation
  warnings for any problems found.

  When the file does not exist, returns only defaults with an empty warning
  list — this is the normal case for new users.
  """
  @spec load_keybindings() :: load_result()
  def load_keybindings do
    default_parsed = parse_bindings(default_bindings())
    path = keybindings_path()

    case File.read(path) do
      {:error, :enoent} ->
        %{bindings: default_parsed, warnings: []}

      {:error, reason} ->
        %{
          bindings: default_parsed,
          warnings: [
            %{
              type: :parse_error,
              severity: :error,
              message: "Failed to read keybindings.json: #{:file.format_error(reason)}",
              key: nil,
              context: nil,
              action: nil,
              suggestion: nil
            }
          ]
        }

      {:ok, content} ->
        parse_user_keybindings_content(content, default_parsed)
    end
  end

  defp parse_user_keybindings_content(content, default_parsed) do
    case Jason.decode(content) do
      {:error, reason} ->
        %{
          bindings: default_parsed,
          warnings: [
            %{
              type: :parse_error,
              severity: :error,
              message: "keybindings.json is not valid JSON: #{Exception.message(reason)}",
              key: nil,
              context: nil,
              action: nil,
              suggestion: nil
            }
          ]
        }

      {:ok, parsed} ->
        case parsed do
          %{"bindings" => bindings_raw} when is_list(bindings_raw) ->
            {user_blocks, block_warnings} = parse_user_blocks(bindings_raw)
            duplicate_warnings = check_duplicate_keys_in_json(content)

            user_parsed = parse_user_config_blocks(user_blocks)
            merged = default_parsed ++ user_parsed

            validation_warnings = validate_user_config(bindings_raw)

            all_warnings =
              (duplicate_warnings ++ block_warnings ++ validation_warnings)
              |> dedup_warnings()

            %{bindings: merged, warnings: all_warnings}

          %{"bindings" => _} ->
            %{
              bindings: default_parsed,
              warnings: [
                %{
                  type: :parse_error,
                  severity: :error,
                  message: ~s("bindings" must be an array),
                  key: nil,
                  context: nil,
                  action: nil,
                  suggestion: "Set \"bindings\" to an array of keybinding blocks"
                }
              ]
            }

          _ ->
            %{
              bindings: default_parsed,
              warnings: [
                %{
                  type: :parse_error,
                  severity: :error,
                  message: ~s(keybindings.json must have a "bindings" array),
                  key: nil,
                  context: nil,
                  action: nil,
                  suggestion: ~s(Use format: { "bindings": [ ... ] })
                }
              ]
            }
        end
    end
  end

  defp parse_user_blocks(raw_blocks) do
    {blocks, warnings} =
      raw_blocks
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {raw, idx}, {acc_blocks, acc_warnings} ->
        case parse_one_user_block(raw, idx) do
          {:ok, block} -> {acc_blocks ++ [block], acc_warnings}
          {:error, w} -> {acc_blocks, acc_warnings ++ [w]}
        end
      end)

    {blocks, warnings}
  end

  defp parse_one_user_block(%{"context" => ctx_str, "bindings" => bindings_map}, _idx)
       when is_map(bindings_map) do
    case Map.get(@context_string_map, ctx_str) do
      nil ->
        {:error,
         %{
           type: :invalid_context,
           severity: :error,
           message: ~s(Unknown context "#{ctx_str}"),
           key: nil,
           context: ctx_str,
           action: nil,
           suggestion:
             "Valid contexts: #{@context_string_map |> Map.keys() |> Enum.join(", ")}"
         }}

      context_atom ->
        actions =
          Map.new(bindings_map, fn {k, v} ->
            action =
              cond do
                v == nil -> nil
                is_binary(v) and String.starts_with?(v, "command:") -> {:command, String.slice(v, 8..-1//1)}
                is_binary(v) ->
                  normalized = String.replace(v, ":", "_")
                  try do
                    String.to_existing_atom(normalized)
                  rescue
                    ArgumentError -> nil
                  end
                true -> nil
              end

            {k, action}
          end)

        {:ok, %{context: context_atom, bindings: actions}}
    end
  end

  defp parse_one_user_block(raw, idx) when is_map(raw) do
    {:error,
     %{
       type: :parse_error,
       severity: :error,
       message: "Keybinding block #{idx + 1} missing required \"context\" or \"bindings\" field",
       key: nil,
       context: nil,
       action: nil,
       suggestion: ~s|Each block must have "context" (string) and "bindings" (object)|
     }}
  end

  defp parse_one_user_block(_, idx) do
    {:error,
     %{
       type: :parse_error,
       severity: :error,
       message: "Keybinding block #{idx + 1} is not an object",
       key: nil,
       context: nil,
       action: nil,
       suggestion: nil
     }}
  end

  defp parse_user_config_blocks(blocks) do
    Enum.flat_map(blocks, fn block ->
      Enum.map(block.bindings, fn {key_str, action} ->
        %{
          chord: parse_chord(key_str),
          action: action,
          context: block.context
        }
      end)
    end)
  end

  # ---------------------------------------------------------------------------
  # Template generator
  # ---------------------------------------------------------------------------

  @doc """
  Generate a template `keybindings.json` file content.

  Creates a fully valid JSON file with all default bindings that users can
  customise. Reserved shortcuts (ctrl+c, ctrl+d, ctrl+m) are excluded.
  """
  @spec generate_keybindings_template() :: String.t()
  def generate_keybindings_template do
    non_rebindable_set =
      MapSet.new(Enum.map(@non_rebindable, fn r -> normalize_key_for_comparison(r.key) end))

    filtered_blocks =
      default_bindings()
      |> Enum.map(fn block ->
        filtered_bindings =
          block.bindings
          |> Enum.reject(fn {k, _v} ->
            MapSet.member?(non_rebindable_set, normalize_key_for_comparison(k))
          end)
          |> Enum.map(fn {k, v} -> {k, action_to_string_for_template(v)} end)
          |> Map.new()

        %{context: context_atom_to_string(block.context), bindings: filtered_bindings}
      end)
      |> Enum.reject(fn b -> map_size(b.bindings) == 0 end)

    config = %{
      "$schema" => "https://www.schemastore.org/claude-code-keybindings.json",
      "$docs" => "https://code.claude.com/docs/en/keybindings",
      "bindings" => filtered_blocks
    }

    Jason.encode!(config, pretty: true) <> "\n"
  end

  defp action_to_string_for_template(nil), do: nil
  defp action_to_string_for_template(atom) when is_atom(atom), do: atom_action_to_json_string(atom)
  defp action_to_string_for_template({:command, cmd}), do: "command:#{cmd}"
  defp action_to_string_for_template(s) when is_binary(s), do: s

  defp atom_action_to_json_string(atom) do
    # Convert atom like :app_interrupt to "app:interrupt"
    # We know actions use the first underscore as the colon separator
    s = Atom.to_string(atom)
    case String.split(s, "_", parts: 2) do
      [ns, rest] -> "#{ns}:#{rest}"
      [single] -> single
    end
  end

  defp context_atom_to_string(atom) do
    # Convert :history_search -> "HistorySearch" etc.
    atom
    |> Atom.to_string()
    |> String.split("_")
    |> Enum.map(&String.capitalize/1)
    |> Enum.join()
  end

  # ---------------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------------

  @doc """
  Validate user keybinding config.

  Accepts the raw decoded JSON value (should be a list of block maps).
  Returns a list of `t:keybinding_warning/0`.
  """
  @spec validate_user_config(term()) :: [keybinding_warning()]
  def validate_user_config(user_blocks) when not is_list(user_blocks) do
    [
      %{
        type: :parse_error,
        severity: :error,
        message: "keybindings.json must contain an array",
        key: nil,
        context: nil,
        action: nil,
        suggestion: "Wrap your bindings in [ ]"
      }
    ]
  end

  def validate_user_config(user_blocks) when is_list(user_blocks) do
    user_blocks
    |> Enum.with_index()
    |> Enum.flat_map(fn {block, idx} -> validate_block(block, idx) end)
  end

  defp validate_block(block, block_idx) when not is_map(block) do
    [
      %{
        type: :parse_error,
        severity: :error,
        message: "Keybinding block #{block_idx + 1} is not an object",
        key: nil,
        context: nil,
        action: nil,
        suggestion: nil
      }
    ]
  end

  defp validate_block(block, block_idx) when is_map(block) do
    warnings = []
    raw_ctx = Map.get(block, "context")
    ctx_name = if is_binary(raw_ctx), do: Map.get(@context_string_map, raw_ctx), else: nil

    ctx_warnings =
      cond do
        !is_binary(raw_ctx) ->
          [
            %{
              type: :parse_error,
              severity: :error,
              message: "Keybinding block #{block_idx + 1} missing \"context\" field",
              key: nil,
              context: nil,
              action: nil,
              suggestion: nil
            }
          ]

        ctx_name == nil ->
          [
            %{
              type: :invalid_context,
              severity: :error,
              message: ~s(Unknown context "#{raw_ctx}"),
              key: nil,
              context: raw_ctx,
              action: nil,
              suggestion:
                "Valid contexts: #{@context_string_map |> Map.keys() |> Enum.join(", ")}"
            }
          ]

        true ->
          []
      end

    bindings_raw = Map.get(block, "bindings")

    bindings_warnings =
      if !is_map(bindings_raw) do
        [
          %{
            type: :parse_error,
            severity: :error,
            message: "Keybinding block #{block_idx + 1} missing \"bindings\" field",
            key: nil,
            context: nil,
            action: nil,
            suggestion: nil
          }
        ]
      else
        Enum.flat_map(bindings_raw, fn {key, action} ->
          key_warnings = validate_keystroke_string(key, raw_ctx)
          action_warnings = validate_action(key, action, raw_ctx)
          key_warnings ++ action_warnings
        end)
      end

    warnings ++ ctx_warnings ++ bindings_warnings
  end

  defp validate_keystroke_string(keystroke, context) do
    parts = keystroke |> String.downcase() |> String.split("+")

    has_empty =
      Enum.any?(parts, fn p -> String.trim(p) == "" end)

    if has_empty do
      [
        %{
          type: :parse_error,
          severity: :error,
          message: ~s(Empty key part in "#{keystroke}"),
          key: keystroke,
          context: context,
          action: nil,
          suggestion: ~s(Remove extra "+" characters)
        }
      ]
    else
      parsed = parse_keystroke(keystroke)

      if parsed.key == "" and not parsed.ctrl and not parsed.alt and not parsed.shift and
           not parsed.meta do
        [
          %{
            type: :parse_error,
            severity: :error,
            message: ~s(Could not parse keystroke "#{keystroke}"),
            key: keystroke,
            context: context,
            action: nil,
            suggestion: nil
          }
        ]
      else
        []
      end
    end
  end

  defp validate_action(key, action, context) do
    cond do
      action == nil ->
        []

      not is_binary(action) ->
        [
          %{
            type: :invalid_action,
            severity: :error,
            message: ~s(Invalid action for "#{key}": must be a string or null),
            key: key,
            context: context,
            action: nil,
            suggestion: nil
          }
        ]

      String.starts_with?(action, "command:") ->
        validate_command_action(key, action, context)

      action == "voice:pushToTalk" ->
        validate_voice_push_to_talk(key, context)

      true ->
        []
    end
  end

  defp validate_command_action(key, action, context) do
    format_ok = Regex.match?(~r/^command:[a-zA-Z0-9:\-_]+$/, action)
    context_ok = context == "Chat"

    format_warning =
      if not format_ok do
        [
          %{
            type: :invalid_action,
            severity: :warning,
            message:
              ~s(Invalid command binding "#{action}" for "#{key}": command name may only contain alphanumeric characters, colons, hyphens, and underscores),
            key: key,
            context: context,
            action: action,
            suggestion: nil
          }
        ]
      else
        []
      end

    context_warning =
      if context != nil and not context_ok do
        [
          %{
            type: :invalid_action,
            severity: :warning,
            message:
              ~s(Command binding "#{action}" must be in "Chat" context, not "#{context}"),
            key: key,
            context: context,
            action: action,
            suggestion: ~s(Move this binding to a block with "context": "Chat")
          }
        ]
      else
        []
      end

    format_warning ++ context_warning
  end

  defp validate_voice_push_to_talk(key, context) do
    ks = parse_chord(key) |> List.first()

    if ks != nil and not ks.ctrl and not ks.alt and not ks.shift and not ks.meta and
         not ks.super and Regex.match?(~r/^[a-z]$/, ks.key) do
      [
        %{
          type: :invalid_action,
          severity: :warning,
          message:
            ~s(Binding "#{key}" to voice:pushToTalk prints into the input during warmup; use space or a modifier combo like meta+k),
          key: key,
          context: context,
          action: "voice:pushToTalk",
          suggestion: nil
        }
      ]
    else
      []
    end
  end

  @doc """
  Check for duplicate keys within the same bindings block in a raw JSON string.

  JSON.decode/1 silently uses the last value for duplicate keys, so this
  function inspects the raw string to warn users about earlier values being
  dropped.
  """
  @spec check_duplicate_keys_in_json(String.t()) :: [keybinding_warning()]
  def check_duplicate_keys_in_json(json_string) do
    # Match each "bindings" : { ... } block
    bindings_pattern = ~r/"bindings"\s*:\s*\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}/

    Regex.scan(bindings_pattern, json_string, capture: :all_but_first, return: :index)
    |> Enum.flat_map(fn [{start_byte, _len}] ->
      # Find context for this block by looking backwards
      prefix = binary_part(json_string, 0, start_byte)

      context =
        case Regex.run(~r/"context"\s*:\s*"([^"]+)"[^{]*$/, prefix) do
          [_, ctx] -> ctx
          _ -> "unknown"
        end

      # Find the block content and scan for duplicate keys
      case Regex.run(bindings_pattern, json_string, return: :index) do
        [{_start, _total_len}, {content_start, content_len}] ->
          block_content = binary_part(json_string, content_start, content_len)
          find_duplicate_keys(block_content, context)

        _ ->
          []
      end
    end)
  end

  defp find_duplicate_keys(content, context) do
    key_pattern = ~r/"([^"]+)"\s*:/

    Regex.scan(key_pattern, content, capture: :all_but_first)
    |> Enum.map(fn [k] -> k end)
    |> Enum.reduce({%{}, []}, fn key, {seen, warnings} ->
      count = Map.get(seen, key, 0) + 1
      new_seen = Map.put(seen, key, count)

      if count == 2 do
        w = %{
          type: :duplicate,
          severity: :warning,
          message: ~s(Duplicate key "#{key}" in #{context} bindings),
          key: key,
          context: context,
          action: nil,
          suggestion:
            "This key appears multiple times in the same context. JSON uses the last value, earlier values are ignored."
        }

        {new_seen, warnings ++ [w]}
      else
        {new_seen, warnings}
      end
    end)
    |> elem(1)
  end

  @doc """
  Check for duplicate bindings within the same context across a list of blocks.
  """
  @spec check_duplicates([map()]) :: [keybinding_warning()]
  def check_duplicates(blocks) do
    {_, warnings} =
      Enum.reduce(blocks, {%{}, []}, fn block, {seen_by_ctx, warnings} ->
        ctx_map = Map.get(seen_by_ctx, block.context, %{})

        {new_ctx_map, new_warnings} =
          Enum.reduce(block.bindings, {ctx_map, warnings}, fn {key, action},
                                                               {ctx_acc, warn_acc} ->
            normalized = normalize_key_for_comparison(key)
            existing = Map.get(ctx_acc, normalized)

            new_warnings =
              if existing != nil and existing != action do
                warn_acc ++
                  [
                    %{
                      type: :duplicate,
                      severity: :warning,
                      message: ~s(Duplicate binding "#{key}" in #{block.context} context),
                      key: key,
                      context: to_string(block.context),
                      action: if(action == nil, do: "null (unbind)", else: to_string(action)),
                      suggestion:
                        ~s(Previously bound to "#{existing}". Only the last binding will be used.)
                    }
                  ]
              else
                warn_acc
              end

            {Map.put(ctx_acc, normalized, action || "null"), new_warnings}
          end)

        {Map.put(seen_by_ctx, block.context, new_ctx_map), new_warnings}
      end)

    warnings
  end

  @doc """
  Check for reserved shortcuts in a list of parsed bindings.
  """
  @spec check_reserved_shortcuts([parsed_binding()]) :: [keybinding_warning()]
  def check_reserved_shortcuts(bindings) do
    reserved = get_reserved_shortcuts()

    Enum.flat_map(bindings, fn binding ->
      key_display = chord_to_string(binding.chord)
      normalized = normalize_key_for_comparison(key_display)

      Enum.flat_map(reserved, fn res ->
        if normalize_key_for_comparison(res.key) == normalized do
          [
            %{
              type: :reserved,
              severity: res.severity,
              message: ~s("#{key_display}" may not work: #{res.reason}),
              key: key_display,
              context: to_string(binding.context),
              action: if(binding.action == nil, do: nil, else: action_to_string(binding.action)),
              suggestion: nil
            }
          ]
        else
          []
        end
      end)
    end)
  end

  @doc "Get all reserved shortcuts for the current platform."
  @spec get_reserved_shortcuts() :: [map()]
  def get_reserved_shortcuts do
    reserved = @non_rebindable ++ @terminal_reserved

    case :os.type() do
      {:unix, :darwin} -> reserved ++ @macos_reserved
      _ -> reserved
    end
  end

  @doc """
  Normalize a key string for comparison (lowercase, sorted modifiers).

  Chord steps (space-separated) are normalized per step.
  """
  @spec normalize_key_for_comparison(String.t()) :: String.t()
  def normalize_key_for_comparison(key) do
    key
    |> String.trim()
    |> String.split(~r/\s+/)
    |> Enum.map(&normalize_step/1)
    |> Enum.join(" ")
  end

  defp normalize_step(step) do
    parts = String.split(step, "+")
    modifiers = []
    main_key = ""

    {modifiers, main_key} =
      Enum.reduce(parts, {modifiers, main_key}, fn part, {mods, mk} ->
        lower = part |> String.trim() |> String.downcase()

        case lower do
          "ctrl" -> {mods ++ ["ctrl"], mk}
          "control" -> {mods ++ ["ctrl"], mk}
          "alt" -> {mods ++ ["alt"], mk}
          "opt" -> {mods ++ ["alt"], mk}
          "option" -> {mods ++ ["alt"], mk}
          "meta" -> {mods ++ ["meta"], mk}
          "cmd" -> {mods ++ ["cmd"], mk}
          "command" -> {mods ++ ["cmd"], mk}
          "shift" -> {mods ++ ["shift"], mk}
          _ -> {mods, lower}
        end
      end)

    sorted_mods = Enum.sort(modifiers)
    Enum.join(sorted_mods ++ [main_key], "+")
  end

  @doc "Format a single warning for display."
  @spec format_warning(keybinding_warning()) :: String.t()
  def format_warning(warning) do
    icon = if warning.severity == :error, do: "✗", else: "⚠"
    msg = "#{icon} Keybinding #{warning.severity}: #{warning.message}"

    if warning.suggestion do
      msg <> "\n  #{warning.suggestion}"
    else
      msg
    end
  end

  @doc "Format multiple warnings for display."
  @spec format_warnings([keybinding_warning()]) :: String.t()
  def format_warnings([]), do: ""

  def format_warnings(warnings) do
    errors = Enum.filter(warnings, fn w -> w.severity == :error end)
    warns = Enum.filter(warnings, fn w -> w.severity == :warning end)

    lines = []

    lines =
      if errors != [] do
        count = length(errors)
        word = if count == 1, do: "error", else: "errors"
        header = "Found #{count} keybinding #{word}:"
        lines ++ [header | Enum.map(errors, &format_warning/1)]
      else
        lines
      end

    lines =
      if warns != [] do
        prefix = if lines != [], do: [""], else: []
        count = length(warns)
        word = if count == 1, do: "warning", else: "warnings"
        header = "Found #{count} keybinding #{word}:"
        lines ++ prefix ++ [header | Enum.map(warns, &format_warning/1)]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  defp dedup_warnings(warnings) do
    {_, result} =
      Enum.reduce(warnings, {MapSet.new(), []}, fn w, {seen, acc} ->
        key = "#{w.type}:#{w.key}:#{w.context}"

        if MapSet.member?(seen, key) do
          {seen, acc}
        else
          {MapSet.put(seen, key), acc ++ [w]}
        end
      end)

    result
  end

  # ---------------------------------------------------------------------------
  # Context / action metadata accessors
  # ---------------------------------------------------------------------------

  @doc "Returns all valid context name atoms."
  @spec contexts() :: [context_name()]
  def contexts, do: @contexts

  @doc "Returns human-readable description for a context."
  @spec context_description(context_name()) :: String.t() | nil
  def context_description(ctx), do: Map.get(@context_descriptions, ctx)
end
