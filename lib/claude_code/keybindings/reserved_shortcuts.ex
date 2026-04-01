defmodule ClaudeCode.Keybindings.ReservedShortcuts do
  @moduledoc """
  Reserved shortcut definitions and key normalization.

  Ported from: src/keybindings/reservedShortcuts.ts

  Defines shortcuts that cannot be rebound (hardcoded app shortcuts) and
  shortcuts that are typically intercepted by the OS or terminal before
  reaching the application.
  """

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc """
  A shortcut that is reserved (either non-rebindable or platform-reserved).

  * `:key`      – the key string (e.g. `"ctrl+c"`)
  * `:reason`   – human-readable reason
  * `:severity` – `:error` if it will never work, `:warning` if it may not
  """
  @type reserved_shortcut :: %{
          key: String.t(),
          reason: String.t(),
          severity: :error | :warning
        }

  # ── Non-rebindable shortcuts ────────────────────────────────────────────────

  @doc "Shortcuts hardcoded in the application that cannot be rebound."
  @spec non_rebindable() :: [reserved_shortcut()]
  def non_rebindable do
    [
      %{
        key: "ctrl+c",
        reason: "Cannot be rebound - used for interrupt/exit (hardcoded)",
        severity: :error
      },
      %{
        key: "ctrl+d",
        reason: "Cannot be rebound - used for exit (hardcoded)",
        severity: :error
      },
      %{
        key: "ctrl+m",
        reason: "Cannot be rebound - identical to Enter in terminals (both send CR)",
        severity: :error
      }
    ]
  end

  # ── Terminal-reserved shortcuts ────────────────────────────────────────────

  @doc """
  Terminal control shortcuts intercepted by the terminal/OS.

  Note: ctrl+s (XOFF) and ctrl+q (XON) are NOT included because most modern
  terminals disable flow control by default, and ctrl+s is used for stash.
  """
  @spec terminal_reserved() :: [reserved_shortcut()]
  def terminal_reserved do
    [
      %{
        key: "ctrl+z",
        reason: "Unix process suspend (SIGTSTP)",
        severity: :warning
      },
      %{
        key: "ctrl+\\",
        reason: "Terminal quit signal (SIGQUIT)",
        severity: :error
      }
    ]
  end

  # ── macOS-reserved shortcuts ───────────────────────────────────────────────

  @doc "macOS-specific shortcuts intercepted by the OS."
  @spec macos_reserved() :: [reserved_shortcut()]
  def macos_reserved do
    [
      %{key: "cmd+c", reason: "macOS system copy", severity: :error},
      %{key: "cmd+v", reason: "macOS system paste", severity: :error},
      %{key: "cmd+x", reason: "macOS system cut", severity: :error},
      %{key: "cmd+q", reason: "macOS quit application", severity: :error},
      %{key: "cmd+w", reason: "macOS close window/tab", severity: :error},
      %{key: "cmd+tab", reason: "macOS app switcher", severity: :error},
      %{key: "cmd+space", reason: "macOS Spotlight", severity: :error}
    ]
  end

  # ── Platform-aware getter ──────────────────────────────────────────────────

  @doc """
  Get all reserved shortcuts for a given platform.

  `platform` should be `"macos"`, `"windows"`, or `"linux"`.
  Defaults to `"linux"` if not provided.

  Mirrors `getReservedShortcuts` in `src/keybindings/reservedShortcuts.ts`.
  """
  @spec get_reserved_shortcuts(String.t()) :: [reserved_shortcut()]
  def get_reserved_shortcuts(platform \\ "linux") do
    reserved = non_rebindable() ++ terminal_reserved()

    if platform == "macos" do
      reserved ++ macos_reserved()
    else
      reserved
    end
  end

  # ── Key normalization ──────────────────────────────────────────────────────

  @doc """
  Normalize a key string for comparison (lowercase, sorted modifiers).

  Chords (space-separated steps like `"ctrl+x ctrl+b"`) are normalized
  per-step to avoid mangling multi-keystroke sequences.

  Mirrors `normalizeKeyForComparison` in `src/keybindings/reservedShortcuts.ts`.
  """
  @spec normalize_key_for_comparison(String.t()) :: String.t()
  def normalize_key_for_comparison(key) do
    key
    |> String.trim()
    |> String.split(~r/\s+/)
    |> Enum.map(&normalize_step/1)
    |> Enum.join(" ")
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @modifier_aliases %{
    "control" => "ctrl",
    "option" => "alt",
    "opt" => "alt",
    "command" => "cmd"
  }

  @modifiers ~w(ctrl control alt opt option meta cmd command shift)

  defp normalize_step(step) do
    parts = String.split(step, "+")
    {modifiers, main_key} = Enum.reduce(parts, {[], ""}, fn part, {mods, key} ->
      lower = part |> String.trim() |> String.downcase()

      if lower in @modifiers do
        canonical = Map.get(@modifier_aliases, lower, lower)
        {mods ++ [canonical], key}
      else
        {mods, lower}
      end
    end)

    sorted_mods = Enum.sort(modifiers)
    Enum.join(sorted_mods ++ [main_key], "+")
  end
end
