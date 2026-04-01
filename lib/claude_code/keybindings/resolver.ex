defmodule ClaudeCode.Keybindings.Resolver do
  @moduledoc """
  Resolve key events to actions.

  Ported from: src/keybindings/resolver.ts

  Pure functions — no state, no side effects, just matching logic.  The
  stateful chord accumulator lives in the caller.
  """

  alias ClaudeCode.Keybindings.Match
  alias ClaudeCode.Keybindings.Parser
  alias ClaudeCode.Keybindings.Types

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc """
  Result of a single-chord resolve.

  * `{:match, action}` – binding found
  * `:none`            – no binding for this key in the active contexts
  * `:unbound`         – key is explicitly null-unbound
  """
  @type resolve_result :: {:match, String.t()} | :none | :unbound

  @typedoc """
  Result of a chord-state-aware resolve.

  Additional variants:
  * `{:chord_started, pending}` – key is a prefix for longer chords
  * `:chord_cancelled`          – pending chord was cancelled
  """
  @type chord_resolve_result ::
          resolve_result()
          | {:chord_started, [Types.parsed_keystroke()]}
          | :chord_cancelled

  # ── Simple resolve ─────────────────────────────────────────────────────────

  @doc """
  Resolve a key event to an action (last binding wins).

  Phase 1: single-keystroke bindings only.

  Mirrors `resolveKey` in `src/keybindings/resolver.ts`.
  """
  @spec resolve_key(Match.key_event(), [Types.keybinding_context_name()], [Types.parsed_binding()]) ::
          resolve_result()
  def resolve_key(event, active_contexts, bindings) do
    ctx_set = MapSet.new(active_contexts)

    match =
      bindings
      |> Enum.filter(fn b ->
        length(b.chord) == 1 and MapSet.member?(ctx_set, b.context)
      end)
      |> Enum.filter(&Match.matches_binding(event, &1))
      |> List.last()

    case match do
      nil -> :none
      %{action: nil} -> :unbound
      %{action: action} -> {:match, action}
    end
  end

  @doc """
  Get the display text for an action in a given context.

  Searches in reverse order so user overrides take precedence.

  Mirrors `getBindingDisplayText` in `src/keybindings/resolver.ts`.
  """
  @spec get_binding_display_text(String.t(), Types.keybinding_context_name(), [Types.parsed_binding()]) ::
          String.t() | nil
  def get_binding_display_text(action, context, bindings) do
    binding =
      bindings
      |> Enum.reverse()
      |> Enum.find(fn b -> b.action == action and b.context == context end)

    case binding do
      nil -> nil
      b -> Parser.chord_to_string(b.chord)
    end
  end

  # ── Chord-state-aware resolve ──────────────────────────────────────────────

  @doc """
  Resolve a key event with chord state support.

  Handles multi-keystroke chord bindings like `"ctrl+k ctrl+s"`.

  `pending` is `nil` when not in a chord, or a list of previously-seen
  keystrokes when a chord is in progress.

  Mirrors `resolveKeyWithChordState` in `src/keybindings/resolver.ts`.
  """
  @spec resolve_key_with_chord_state(
          Match.key_event(),
          [Types.keybinding_context_name()],
          [Types.parsed_binding()],
          [Types.parsed_keystroke()] | nil
        ) :: chord_resolve_result()
  def resolve_key_with_chord_state(event, active_contexts, bindings, pending) do
    # Cancel chord on escape.
    if event.escape and pending != nil do
      :chord_cancelled
    else
      current_ks = build_keystroke(event)

      case current_ks do
        nil ->
          if pending != nil, do: :chord_cancelled, else: :none

        ks ->
          test_chord = (pending || []) ++ [ks]
          ctx_set = MapSet.new(active_contexts)
          context_bindings = Enum.filter(bindings, &MapSet.member?(ctx_set, &1.context))

          # Check whether this chord is a prefix for longer bindings.
          # Last non-null winner per chord string determines whether we wait.
          chord_winners =
            Enum.reduce(context_bindings, %{}, fn b, acc ->
              if length(b.chord) > length(test_chord) and chord_prefix_matches?(test_chord, b) do
                Map.put(acc, Parser.chord_to_string(b.chord), b.action)
              else
                acc
              end
            end)

          has_longer = Enum.any?(chord_winners, fn {_, action} -> action != nil end)

          if has_longer do
            {:chord_started, test_chord}
          else
            exact =
              context_bindings
              |> Enum.filter(&chord_exactly_matches?(test_chord, &1))
              |> List.last()

            case exact do
              nil ->
                if pending != nil, do: :chord_cancelled, else: :none

              %{action: nil} ->
                :unbound

              %{action: action} ->
                {:match, action}
            end
          end
      end
    end
  end

  @doc """
  Check if two `ParsedKeystroke` maps are equal.

  Collapses `alt` / `meta` into one logical modifier (legacy terminals
  cannot distinguish them).

  Mirrors `keystrokesEqual` in `src/keybindings/resolver.ts`.
  """
  @spec keystrokes_equal?(Types.parsed_keystroke(), Types.parsed_keystroke()) :: boolean()
  def keystrokes_equal?(a, b) do
    a.key == b.key and
      a.ctrl == b.ctrl and
      a.shift == b.shift and
      (a.alt or a.meta) == (b.alt or b.meta) and
      a.super == b.super
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp build_keystroke(%{key: nil}), do: nil
  defp build_keystroke(%{key: ""}), do: nil

  defp build_keystroke(%{escape: true} = event) do
    %{
      key: "escape",
      ctrl: event.ctrl,
      alt: false,
      shift: event.shift,
      meta: false,
      super: Map.get(event, :super, false)
    }
  end

  defp build_keystroke(event) do
    effective_meta = event.meta

    %{
      key: event.key,
      ctrl: event.ctrl,
      alt: effective_meta,
      shift: event.shift,
      meta: effective_meta,
      super: Map.get(event, :super, false)
    }
  end

  defp chord_prefix_matches?(prefix, binding) do
    length(prefix) < length(binding.chord) and
      Enum.with_index(prefix)
      |> Enum.all?(fn {ks, i} ->
        binding_ks = Enum.at(binding.chord, i)
        binding_ks != nil and keystrokes_equal?(ks, binding_ks)
      end)
  end

  defp chord_exactly_matches?(chord, binding) do
    length(chord) == length(binding.chord) and
      Enum.zip(chord, binding.chord)
      |> Enum.all?(fn {a, b} -> keystrokes_equal?(a, b) end)
  end
end
