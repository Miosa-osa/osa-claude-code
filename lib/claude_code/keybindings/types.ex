defmodule ClaudeCode.Keybindings.Types do
  @moduledoc """
  Core types for the keybinding system.

  Ported from: src/keybindings/schema.ts (contexts + actions) and the
  implicit types from parser.ts / resolver.ts.

  Defines context names, action identifiers, and the structural types used
  throughout the keybinding subsystem.
  """

  # ── Context names ──────────────────────────────────────────────────────────

  @keybinding_contexts ~w(
    Global Chat Autocomplete Confirmation Help Transcript HistorySearch
    Task ThemePicker Settings Tabs Attachments Footer MessageSelector
    DiffDialog ModelPicker Select Plugin
  )

  @typedoc "UI context where keybindings can be applied."
  @type keybinding_context_name :: String.t()

  @doc "All valid keybinding context names."
  @spec keybinding_contexts() :: [keybinding_context_name()]
  def keybinding_contexts, do: @keybinding_contexts

  @doc "Human-readable description for each context."
  @spec context_description(keybinding_context_name()) :: String.t()
  def context_description(ctx) do
    %{
      "Global" => "Active everywhere, regardless of focus",
      "Chat" => "When the chat input is focused",
      "Autocomplete" => "When autocomplete menu is visible",
      "Confirmation" => "When a confirmation/permission dialog is shown",
      "Help" => "When the help overlay is open",
      "Transcript" => "When viewing the transcript",
      "HistorySearch" => "When searching command history (ctrl+r)",
      "Task" => "When a task/agent is running in the foreground",
      "ThemePicker" => "When the theme picker is open",
      "Settings" => "When the settings menu is open",
      "Tabs" => "When tab navigation is active",
      "Attachments" => "When navigating image attachments in a select dialog",
      "Footer" => "When footer indicators are focused",
      "MessageSelector" => "When the message selector (rewind) is open",
      "DiffDialog" => "When the diff dialog is open",
      "ModelPicker" => "When the model picker is open",
      "Select" => "When a select/list component is focused",
      "Plugin" => "When the plugin dialog is open"
    }[ctx] || "Unknown context"
  end

  # ── Action identifiers ─────────────────────────────────────────────────────

  @keybinding_actions ~w(
    app:interrupt app:exit app:toggleTodos app:toggleTranscript app:toggleBrief
    app:toggleTeammatePreview app:toggleTerminal app:redraw app:globalSearch app:quickOpen
    history:search history:previous history:next
    chat:cancel chat:killAgents chat:cycleMode chat:modelPicker chat:fastMode
    chat:thinkingToggle chat:submit chat:newline chat:undo chat:externalEditor
    chat:stash chat:imagePaste chat:messageActions
    autocomplete:accept autocomplete:dismiss autocomplete:previous autocomplete:next
    confirm:yes confirm:no confirm:previous confirm:next confirm:nextField
    confirm:previousField confirm:cycleMode confirm:toggle confirm:toggleExplanation
    tabs:next tabs:previous
    transcript:toggleShowAll transcript:exit
    historySearch:next historySearch:accept historySearch:cancel historySearch:execute
    task:background
    theme:toggleSyntaxHighlighting
    help:dismiss
    attachments:next attachments:previous attachments:remove attachments:exit
    footer:up footer:down footer:next footer:previous footer:openSelected
    footer:clearSelection footer:close
    messageSelector:up messageSelector:down messageSelector:top messageSelector:bottom messageSelector:select
    diff:dismiss diff:previousSource diff:nextSource diff:back diff:viewDetails
    diff:previousFile diff:nextFile
    modelPicker:decreaseEffort modelPicker:increaseEffort
    select:next select:previous select:accept select:cancel
    plugin:toggle plugin:install
    permission:toggleDebug
    settings:search settings:retry settings:close
    voice:pushToTalk
  )

  @typedoc "A known keybinding action identifier string."
  @type keybinding_action :: String.t()

  @doc "All valid keybinding action identifiers."
  @spec keybinding_actions() :: [keybinding_action()]
  def keybinding_actions, do: @keybinding_actions

  # ── Structural types ───────────────────────────────────────────────────────

  @typedoc """
  A single parsed keystroke.

  * `:key`   – canonical key name (e.g. `"escape"`, `"enter"`, `"k"`)
  * `:ctrl`  – Ctrl modifier
  * `:alt`   – Alt/Option modifier
  * `:shift` – Shift modifier
  * `:meta`  – Meta/Alt modifier (alias for alt in terminal contexts)
  * `:super` – Super/Cmd/Win modifier (kitty protocol only)
  """
  @type parsed_keystroke :: %{
          key: String.t(),
          ctrl: boolean(),
          alt: boolean(),
          shift: boolean(),
          meta: boolean(),
          super: boolean()
        }

  @typedoc "A chord — one or more keystrokes that must be pressed in sequence."
  @type chord :: [parsed_keystroke()]

  @typedoc """
  A fully-parsed binding: chord → action in a specific context.

  `action` is `nil` for null-unbindings (explicitly unbound shortcuts).
  """
  @type parsed_binding :: %{
          chord: chord(),
          action: keybinding_action() | nil,
          context: keybinding_context_name()
        }

  @typedoc "A raw keybinding block from config."
  @type keybinding_block :: %{
          context: keybinding_context_name(),
          bindings: %{String.t() => keybinding_action() | nil}
        }
end
