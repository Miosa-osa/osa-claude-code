defmodule ClaudeCode.Constants.Figures do
  @moduledoc """
  Unicode figure / glyph constants used throughout the UI.

  On macOS the filled circle ⏺ is better vertically aligned than ●; on
  other platforms we fall back to ●. All other glyphs are platform-agnostic.

  Ported from: src/constants/figures.ts
  """

  @doc """
  Black circle — uses ⏺ on macOS, ● elsewhere.
  """
  @spec black_circle() :: String.t()
  def black_circle do
    case :os.type() do
      {:unix, :darwin} -> "\u23FA"
      _ -> "\u25CF"
    end
  end

  @doc "Bullet operator: ∙"
  def bullet_operator, do: "\u2219"

  @doc "Teardrop asterisk: ✻"
  def teardrop_asterisk, do: "\u273B"

  @doc "Up arrow ↑ — used for opus 1m merge notice."
  def up_arrow, do: "\u2191"

  @doc "Down arrow ↓ — used for scroll hint."
  def down_arrow, do: "\u2193"

  @doc "Lightning bolt ↯ — used for fast mode indicator."
  def lightning_bolt, do: "\u21AF"

  @doc "Effort level: low ○"
  def effort_low, do: "\u25CB"

  @doc "Effort level: medium ◐"
  def effort_medium, do: "\u25D0"

  @doc "Effort level: high ●"
  def effort_high, do: "\u25CF"

  @doc "Effort level: max ◉ (Opus 4.6 only)"
  def effort_max, do: "\u25C9"

  # ── Media / trigger status ─────────────────────────────────────────────

  @doc "Play icon ▶"
  def play_icon, do: "\u25B6"

  @doc "Pause icon ⏸"
  def pause_icon, do: "\u23F8"

  # ── MCP subscription indicators ────────────────────────────────────────

  @doc "Refresh arrow ↻ — resource update indicator."
  def refresh_arrow, do: "\u21BB"

  @doc "Channel arrow ← — inbound channel message indicator."
  def channel_arrow, do: "\u2190"

  @doc "Injected arrow → — cross-session injected message indicator."
  def injected_arrow, do: "\u2192"

  @doc "Fork glyph ⑂ — fork directive indicator."
  def fork_glyph, do: "\u2442"

  # ── Review status indicators ───────────────────────────────────────────

  @doc "Open diamond ◇ — running (ultrareview)."
  def diamond_open, do: "\u25C7"

  @doc "Filled diamond ◆ — completed/failed (ultrareview)."
  def diamond_filled, do: "\u25C6"

  @doc "Reference mark ※ — komejirushi, away-summary recap marker."
  def reference_mark, do: "\u203B"

  # ── Misc ───────────────────────────────────────────────────────────────

  @doc "Flag icon ⚑ — used for issue flag banner."
  def flag_icon, do: "\u2691"

  @doc "Blockquote bar ▎ — left one-quarter block used as blockquote prefix."
  def blockquote_bar, do: "\u258E"

  @doc "Heavy horizontal ━ — heavy box-drawing horizontal."
  def heavy_horizontal, do: "\u2501"

  # ── Bridge status ──────────────────────────────────────────────────────

  @doc "Spinner frames for bridge status animation."
  @spec bridge_spinner_frames() :: [String.t()]
  def bridge_spinner_frames do
    [
      "\u00B7|\u00B7",
      "\u00B7/\u00B7",
      "\u00B7\u2014\u00B7",
      "\u00B7\\\u00B7"
    ]
  end

  @doc "Bridge ready indicator: ·✔︎·"
  def bridge_ready_indicator, do: "\u00B7\u2714\uFE0E\u00B7"

  @doc "Bridge failed indicator: ×"
  def bridge_failed_indicator, do: "\u00D7"
end
