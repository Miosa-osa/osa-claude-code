defmodule ClaudeCode.Keybindings.Match do
  @moduledoc """
  Key-matching logic for parsed bindings.

  Ported from: src/keybindings/match.ts

  Provides `matches_keystroke/3` which compares an incoming key event against
  a `ParsedKeystroke` target, and `matches_binding/3` which checks single-
  keystroke bindings against an input event.
  """

  alias ClaudeCode.Keybindings.Types

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc """
  A normalized key event from the terminal input layer.

  * `:key`        – canonical key name (same format as ParsedKeystroke)
  * `:ctrl`       – Ctrl modifier pressed
  * `:shift`      – Shift modifier pressed
  * `:meta`       – Meta/Alt modifier pressed (covers both alt and meta)
  * `:super`      – Super/Cmd/Win modifier (kitty protocol)
  * `:escape`     – the Escape key was pressed (special Ink quirk handling)
  """
  @type key_event :: %{
          key: String.t() | nil,
          ctrl: boolean(),
          shift: boolean(),
          meta: boolean(),
          super: boolean(),
          escape: boolean()
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Check if a key event matches a `ParsedKeystroke` target.

  Handles the Ink quirk where `escape` sets `meta: true` — we ignore
  `meta` when matching the escape key itself.

  Mirrors `matchesKeystroke` in `src/keybindings/match.ts`.
  """
  @spec matches_keystroke(key_event(), Types.parsed_keystroke()) :: boolean()
  def matches_keystroke(%{escape: true} = event, target) do
    if target.key != "escape", do: false, else: modifiers_match(%{event | meta: false}, target)
  end

  def matches_keystroke(event, target) do
    event.key == target.key and modifiers_match(event, target)
  end

  @doc """
  Check if a key event matches a single-keystroke binding.

  Multi-keystroke chord bindings always return `false` here (use
  `ClaudeCode.Keybindings.Resolver.resolve_key_with_chord_state/5` instead).

  Mirrors `matchesBinding` in `src/keybindings/match.ts`.
  """
  @spec matches_binding(key_event(), Types.parsed_binding()) :: boolean()
  def matches_binding(event, %{chord: [keystroke]}) do
    matches_keystroke(event, keystroke)
  end

  def matches_binding(_event, _binding), do: false

  # ── Private ────────────────────────────────────────────────────────────────

  # Alt and meta both map to `meta: true` in terminal events (terminal
  # limitation — they can't be distinguished).  A target that wants either
  # `alt` OR `meta` requires `event.meta == true`.
  defp modifiers_match(event, target) do
    event.ctrl == target.ctrl and
      event.shift == target.shift and
      event.meta == (target.alt or target.meta) and
      event.super == target.super
  end
end
