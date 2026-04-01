defmodule ClaudeCode.Vim.Motions do
  @moduledoc """
  Pure functions for resolving vim motions to cursor positions.

  Ported from: src/vim/motions.ts

  All functions are side-effect-free and operate on a `cursor` map that
  mirrors the `Cursor` class from `src/utils/Cursor.ts`.  Cursor operations
  are delegated to `ClaudeCode.Vim.Cursor`.
  """

  alias ClaudeCode.Vim.Cursor

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Resolve a motion key to a target cursor position, applying `count` times.

  Stops early when the cursor stops moving (e.g. already at end of buffer).

  Mirrors `resolveMotion` in `src/vim/motions.ts`.
  """
  @spec resolve_motion(String.t(), Cursor.t(), pos_integer()) :: Cursor.t()
  def resolve_motion(key, cursor, count) do
    Enum.reduce_while(1..count, cursor, fn _, cur ->
      next = apply_single_motion(key, cur)
      if Cursor.equal?(next, cur), do: {:halt, cur}, else: {:cont, next}
    end)
  end

  @doc """
  Returns `true` when the motion is inclusive (includes the character at the
  destination).

  Mirrors `isInclusiveMotion` in `src/vim/motions.ts`.
  """
  @spec inclusive_motion?(String.t()) :: boolean()
  def inclusive_motion?(key), do: key in ["e", "E", "$"]

  @doc """
  Returns `true` when the motion is linewise (operates on full lines when used
  with operators).

  Note: `gj` / `gk` are characterwise exclusive per `:help gj`, not linewise.

  Mirrors `isLinewiseMotion` in `src/vim/motions.ts`.
  """
  @spec linewise_motion?(String.t()) :: boolean()
  def linewise_motion?(key), do: key in ["j", "k", "G"] or key == "gg"

  # ── Private helpers ────────────────────────────────────────────────────────

  defp apply_single_motion(key, cursor) do
    case key do
      "h" -> Cursor.left(cursor)
      "l" -> Cursor.right(cursor)
      "j" -> Cursor.down_logical_line(cursor)
      "k" -> Cursor.up_logical_line(cursor)
      "gj" -> Cursor.down(cursor)
      "gk" -> Cursor.up(cursor)
      "w" -> Cursor.next_vim_word(cursor)
      "b" -> Cursor.prev_vim_word(cursor)
      "e" -> Cursor.end_of_vim_word(cursor)
      "W" -> Cursor.next_word(cursor)
      "B" -> Cursor.prev_word(cursor)
      "E" -> Cursor.end_of_word(cursor)
      "0" -> Cursor.start_of_logical_line(cursor)
      "^" -> Cursor.first_non_blank_in_logical_line(cursor)
      "$" -> Cursor.end_of_logical_line(cursor)
      "G" -> Cursor.start_of_last_line(cursor)
      _ -> cursor
    end
  end
end
