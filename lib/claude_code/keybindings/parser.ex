defmodule ClaudeCode.Keybindings.Parser do
  @moduledoc """
  Parse keystroke strings into `ParsedKeystroke` maps.

  Ported from: src/keybindings/parser.ts

  Handles modifier aliases (`ctrl`/`control`, `alt`/`opt`/`option`/`meta`,
  `cmd`/`command`/`super`/`win`) and converts key names to canonical forms.
  """

  alias ClaudeCode.Keybindings.Types

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Parse a keystroke string like `"ctrl+shift+k"` into a `ParsedKeystroke` map.

  Mirrors `parseKeystroke` in `src/keybindings/parser.ts`.
  """
  @spec parse_keystroke(String.t()) :: Types.parsed_keystroke()
  def parse_keystroke(input) do
    parts = String.split(input, "+")

    base = %{key: "", ctrl: false, alt: false, shift: false, meta: false, super: false}

    Enum.reduce(parts, base, fn part, acc ->
      lower = String.downcase(part)

      case lower do
        "ctrl" -> %{acc | ctrl: true}
        "control" -> %{acc | ctrl: true}
        "alt" -> %{acc | alt: true}
        "opt" -> %{acc | alt: true}
        "option" -> %{acc | alt: true}
        "shift" -> %{acc | shift: true}
        "meta" -> %{acc | meta: true}
        "cmd" -> %{acc | super: true}
        "command" -> %{acc | super: true}
        "super" -> %{acc | super: true}
        "win" -> %{acc | super: true}
        "esc" -> %{acc | key: "escape"}
        "return" -> %{acc | key: "enter"}
        "space" -> %{acc | key: " "}
        "↑" -> %{acc | key: "up"}
        "↓" -> %{acc | key: "down"}
        "←" -> %{acc | key: "left"}
        "→" -> %{acc | key: "right"}
        _ -> %{acc | key: lower}
      end
    end)
  end

  @doc """
  Parse a chord string like `"ctrl+k ctrl+s"` into a list of `ParsedKeystroke` maps.

  A lone `" "` (space) is treated as the space-key binding, not a separator.

  Mirrors `parseChord` in `src/keybindings/parser.ts`.
  """
  @spec parse_chord(String.t()) :: Types.chord()
  def parse_chord(" "), do: [parse_keystroke("space")]

  def parse_chord(input) do
    input
    |> String.trim()
    |> String.split(~r/\s+/)
    |> Enum.map(&parse_keystroke/1)
  end

  @doc """
  Convert a `ParsedKeystroke` to its canonical string representation.

  Mirrors `keystrokeToString` in `src/keybindings/parser.ts`.
  """
  @spec keystroke_to_string(Types.parsed_keystroke()) :: String.t()
  def keystroke_to_string(ks) do
    parts = []
    parts = if ks.ctrl, do: parts ++ ["ctrl"], else: parts
    parts = if ks.alt, do: parts ++ ["alt"], else: parts
    parts = if ks.shift, do: parts ++ ["shift"], else: parts
    parts = if ks.meta, do: parts ++ ["meta"], else: parts
    parts = if ks.super, do: parts ++ ["cmd"], else: parts
    parts = parts ++ [key_to_display_name(ks.key)]
    Enum.join(parts, "+")
  end

  @doc """
  Convert a chord to its canonical string representation.

  Mirrors `chordToString` in `src/keybindings/parser.ts`.
  """
  @spec chord_to_string(Types.chord()) :: String.t()
  def chord_to_string(chord), do: chord |> Enum.map(&keystroke_to_string/1) |> Enum.join(" ")

  @doc """
  Convert a `ParsedKeystroke` to a platform-appropriate display string.

  Uses `"opt"` for alt on macOS, `"alt"` elsewhere.

  Mirrors `keystrokeToDisplayString` in `src/keybindings/parser.ts`.
  """
  @spec keystroke_to_display_string(Types.parsed_keystroke(), String.t()) :: String.t()
  def keystroke_to_display_string(ks, platform \\ "linux") do
    parts = []
    parts = if ks.ctrl, do: parts ++ ["ctrl"], else: parts

    parts =
      if ks.alt or ks.meta do
        label = if platform == "macos", do: "opt", else: "alt"
        parts ++ [label]
      else
        parts
      end

    parts = if ks.shift, do: parts ++ ["shift"], else: parts

    parts =
      if ks.super do
        label = if platform == "macos", do: "cmd", else: "super"
        parts ++ [label]
      else
        parts
      end

    parts = parts ++ [key_to_display_name(ks.key)]
    Enum.join(parts, "+")
  end

  @doc """
  Convert a chord to a platform-appropriate display string.

  Mirrors `chordToDisplayString` in `src/keybindings/parser.ts`.
  """
  @spec chord_to_display_string(Types.chord(), String.t()) :: String.t()
  def chord_to_display_string(chord, platform \\ "linux") do
    chord |> Enum.map(&keystroke_to_display_string(&1, platform)) |> Enum.join(" ")
  end

  @doc """
  Parse keybinding blocks from a raw config list into a flat list of
  `ParsedBinding` maps.

  Mirrors `parseBindings` in `src/keybindings/parser.ts`.
  """
  @spec parse_bindings([Types.keybinding_block()]) :: [Types.parsed_binding()]
  def parse_bindings(blocks) do
    Enum.flat_map(blocks, fn block ->
      Enum.map(block.bindings, fn {key, action} ->
        %{
          chord: parse_chord(key),
          action: action,
          context: block.context
        }
      end)
    end)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp key_to_display_name(key) do
    %{
      "escape" => "Esc",
      " " => "Space",
      "tab" => "tab",
      "enter" => "Enter",
      "backspace" => "Backspace",
      "delete" => "Delete",
      "up" => "↑",
      "down" => "↓",
      "left" => "←",
      "right" => "→",
      "pageup" => "PageUp",
      "pagedown" => "PageDown",
      "home" => "Home",
      "end" => "End"
    }[key] || key
  end
end
