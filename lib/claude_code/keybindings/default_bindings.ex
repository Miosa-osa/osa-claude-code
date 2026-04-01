defmodule ClaudeCode.Keybindings.DefaultBindings do
  @moduledoc """
  Default keybindings matching current Claude Code behaviour.

  Ported from: src/keybindings/defaultBindings.ts

  These bindings are loaded first; user keybindings (from keybindings.json)
  are appended afterwards and therefore override defaults via last-binding-wins
  resolution.

  Platform-specific notes
  -----------------------
  * `image_paste_key/1` – `"alt+v"` on Windows (ctrl+v is system paste),
    `"ctrl+v"` elsewhere.
  * `mode_cycle_key/1` – `"shift+tab"` when the terminal supports VT mode;
    `"meta+m"` as a Windows fallback.  The Elixir port always uses the
    `shift+tab` default unless the caller overrides it.

  Feature-flag notes
  ------------------
  The TypeScript source gates several bindings behind Bun `feature()` flags
  (KAIROS, QUICK_SEARCH, TERMINAL_PANEL, MESSAGE_ACTIONS, VOICE_MODE).
  In the Elixir port those gates are expressed via `include_*` options passed
  to `default_bindings/1`, so callers can opt in selectively.
  """

  alias ClaudeCode.Keybindings.Types

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Return the full list of default keybinding blocks.

  Options (all boolean, default `false`):
  * `:platform`          – `"linux"` | `"macos"` | `"windows"` (default: `"linux"`)
  * `:include_kairos`    – include `app:toggleBrief`
  * `:include_kairos_brief` – same as `:include_kairos`
  * `:include_quick_search`  – include globalSearch / quickOpen bindings
  * `:include_terminal_panel` – include `app:toggleTerminal`
  * `:include_message_actions` – include MessageActions context
  * `:include_voice_mode` – include `voice:pushToTalk`
  * `:supports_vt_mode`  – use `"shift+tab"` for mode cycle (default `true`)

  Mirrors `DEFAULT_BINDINGS` in `src/keybindings/defaultBindings.ts`.
  """
  @spec default_bindings(keyword()) :: [Types.keybinding_block()]
  def default_bindings(opts \\ []) do
    platform = Keyword.get(opts, :platform, "linux")
    vt_mode = Keyword.get(opts, :supports_vt_mode, true)

    image_paste_key = if platform == "windows", do: "alt+v", else: "ctrl+v"
    mode_cycle_key = if vt_mode, do: "shift+tab", else: "meta+m"

    global = build_global(opts)
    chat = build_chat(opts, image_paste_key, mode_cycle_key)
    message_actions = maybe_message_actions(opts)

    [
      global,
      chat,
      %{
        context: "Autocomplete",
        bindings: %{
          "tab" => "autocomplete:accept",
          "escape" => "autocomplete:dismiss",
          "up" => "autocomplete:previous",
          "down" => "autocomplete:next"
        }
      },
      %{
        context: "Settings",
        bindings: %{
          "escape" => "confirm:no",
          "up" => "select:previous",
          "down" => "select:next",
          "k" => "select:previous",
          "j" => "select:next",
          "ctrl+p" => "select:previous",
          "ctrl+n" => "select:next",
          "space" => "select:accept",
          "enter" => "settings:close",
          "/" => "settings:search",
          "r" => "settings:retry"
        }
      },
      %{
        context: "Confirmation",
        bindings: %{
          "y" => "confirm:yes",
          "n" => "confirm:no",
          "enter" => "confirm:yes",
          "escape" => "confirm:no",
          "up" => "confirm:previous",
          "down" => "confirm:next",
          "tab" => "confirm:nextField",
          "space" => "confirm:toggle",
          "shift+tab" => "confirm:cycleMode",
          "ctrl+e" => "confirm:toggleExplanation",
          "ctrl+d" => "permission:toggleDebug"
        }
      },
      %{
        context: "Tabs",
        bindings: %{
          "tab" => "tabs:next",
          "shift+tab" => "tabs:previous",
          "right" => "tabs:next",
          "left" => "tabs:previous"
        }
      },
      %{
        context: "Transcript",
        bindings: %{
          "ctrl+e" => "transcript:toggleShowAll",
          "ctrl+c" => "transcript:exit",
          "escape" => "transcript:exit",
          "q" => "transcript:exit"
        }
      },
      %{
        context: "HistorySearch",
        bindings: %{
          "ctrl+r" => "historySearch:next",
          "escape" => "historySearch:accept",
          "tab" => "historySearch:accept",
          "ctrl+c" => "historySearch:cancel",
          "enter" => "historySearch:execute"
        }
      },
      %{
        context: "Task",
        bindings: %{
          "ctrl+b" => "task:background"
        }
      },
      %{
        context: "ThemePicker",
        bindings: %{
          "ctrl+t" => "theme:toggleSyntaxHighlighting"
        }
      },
      %{
        context: "Help",
        bindings: %{
          "escape" => "help:dismiss"
        }
      },
      %{
        context: "Attachments",
        bindings: %{
          "right" => "attachments:next",
          "left" => "attachments:previous",
          "backspace" => "attachments:remove",
          "delete" => "attachments:remove",
          "down" => "attachments:exit",
          "escape" => "attachments:exit"
        }
      },
      %{
        context: "Footer",
        bindings: %{
          "up" => "footer:up",
          "ctrl+p" => "footer:up",
          "down" => "footer:down",
          "ctrl+n" => "footer:down",
          "right" => "footer:next",
          "left" => "footer:previous",
          "enter" => "footer:openSelected",
          "escape" => "footer:clearSelection"
        }
      },
      %{
        context: "MessageSelector",
        bindings: %{
          "up" => "messageSelector:up",
          "down" => "messageSelector:down",
          "k" => "messageSelector:up",
          "j" => "messageSelector:down",
          "ctrl+p" => "messageSelector:up",
          "ctrl+n" => "messageSelector:down",
          "ctrl+up" => "messageSelector:top",
          "shift+up" => "messageSelector:top",
          "meta+up" => "messageSelector:top",
          "shift+k" => "messageSelector:top",
          "ctrl+down" => "messageSelector:bottom",
          "shift+down" => "messageSelector:bottom",
          "meta+down" => "messageSelector:bottom",
          "shift+j" => "messageSelector:bottom",
          "enter" => "messageSelector:select"
        }
      }
      | message_actions
    ] ++
      [
        %{
          context: "DiffDialog",
          bindings: %{
            "escape" => "diff:dismiss",
            "left" => "diff:previousSource",
            "right" => "diff:nextSource",
            "up" => "diff:previousFile",
            "down" => "diff:nextFile",
            "enter" => "diff:viewDetails"
          }
        },
        %{
          context: "ModelPicker",
          bindings: %{
            "left" => "modelPicker:decreaseEffort",
            "right" => "modelPicker:increaseEffort"
          }
        },
        %{
          context: "Select",
          bindings: %{
            "up" => "select:previous",
            "down" => "select:next",
            "j" => "select:next",
            "k" => "select:previous",
            "ctrl+n" => "select:next",
            "ctrl+p" => "select:previous",
            "enter" => "select:accept",
            "escape" => "select:cancel"
          }
        },
        %{
          context: "Plugin",
          bindings: %{
            "space" => "plugin:toggle",
            "i" => "plugin:install"
          }
        }
      ]
  end

  # ── Private builders ───────────────────────────────────────────────────────

  defp build_global(opts) do
    bindings = %{
      "ctrl+c" => "app:interrupt",
      "ctrl+d" => "app:exit",
      "ctrl+l" => "app:redraw",
      "ctrl+t" => "app:toggleTodos",
      "ctrl+o" => "app:toggleTranscript",
      "ctrl+shift+o" => "app:toggleTeammatePreview",
      "ctrl+r" => "history:search"
    }

    bindings =
      if Keyword.get(opts, :include_kairos, false) or
           Keyword.get(opts, :include_kairos_brief, false) do
        Map.put(bindings, "ctrl+shift+b", "app:toggleBrief")
      else
        bindings
      end

    bindings =
      if Keyword.get(opts, :include_quick_search, false) do
        bindings
        |> Map.put("ctrl+shift+f", "app:globalSearch")
        |> Map.put("cmd+shift+f", "app:globalSearch")
        |> Map.put("ctrl+shift+p", "app:quickOpen")
        |> Map.put("cmd+shift+p", "app:quickOpen")
      else
        bindings
      end

    bindings =
      if Keyword.get(opts, :include_terminal_panel, false) do
        Map.put(bindings, "meta+j", "app:toggleTerminal")
      else
        bindings
      end

    %{context: "Global", bindings: bindings}
  end

  defp build_chat(opts, image_paste_key, mode_cycle_key) do
    bindings = %{
      "escape" => "chat:cancel",
      "ctrl+x ctrl+k" => "chat:killAgents",
      mode_cycle_key => "chat:cycleMode",
      "meta+p" => "chat:modelPicker",
      "meta+o" => "chat:fastMode",
      "meta+t" => "chat:thinkingToggle",
      "enter" => "chat:submit",
      "up" => "history:previous",
      "down" => "history:next",
      "ctrl+_" => "chat:undo",
      "ctrl+shift+-" => "chat:undo",
      "ctrl+x ctrl+e" => "chat:externalEditor",
      "ctrl+g" => "chat:externalEditor",
      "ctrl+s" => "chat:stash",
      image_paste_key => "chat:imagePaste"
    }

    bindings =
      if Keyword.get(opts, :include_message_actions, false) do
        Map.put(bindings, "shift+up", "chat:messageActions")
      else
        bindings
      end

    bindings =
      if Keyword.get(opts, :include_voice_mode, false) do
        Map.put(bindings, "space", "voice:pushToTalk")
      else
        bindings
      end

    %{context: "Chat", bindings: bindings}
  end

  defp maybe_message_actions(opts) do
    if Keyword.get(opts, :include_message_actions, false) do
      [
        %{
          context: "MessageActions",
          bindings: %{
            "up" => "messageActions:prev",
            "down" => "messageActions:next",
            "k" => "messageActions:prev",
            "j" => "messageActions:next",
            "meta+up" => "messageActions:top",
            "meta+down" => "messageActions:bottom",
            "super+up" => "messageActions:top",
            "super+down" => "messageActions:bottom",
            "shift+up" => "messageActions:prevUser",
            "shift+down" => "messageActions:nextUser",
            "escape" => "messageActions:escape",
            "ctrl+c" => "messageActions:ctrlc",
            "enter" => "messageActions:enter",
            "c" => "messageActions:c",
            "p" => "messageActions:p"
          }
        }
      ]
    else
      []
    end
  end
end
