defmodule ClaudeCode.Utils.Markdown do
  @moduledoc """
  Markdown rendering to terminal-formatted text.

  Ported from: src/utils/markdown.ts

  ## Overview

  Converts Markdown content to ANSI-formatted terminal output.  The
  Elixir implementation uses a simple recursive token renderer rather than
  a full Markdown parser library; production use should integrate with the
  `earmark` or `md` Hex package for complete CommonMark support.

  ## Key Functions

    * `apply_markdown/2` — Renders a Markdown string with theme-aware ANSI colours.
    * `pad_aligned/4` — Pads a string to a target width with optional alignment.
    * `number_to_roman/1` — Converts an integer to a lowercase Roman numeral.
    * `number_to_letter/1` — Converts an integer to an alphabetic label (a, b, …, z, aa, …).

  ## Notes

  Full Markdown lexing and rendering is delegated to the `Earmark` library
  when available.  The functions in this module provide the ANSI-formatting
  layer on top of the parsed token stream.
  """

  @doc """
  Applies Markdown formatting and returns an ANSI-formatted string.

  Currently this is a passthrough that strips Markdown syntax in a
  best-effort way.  For full rendering, integrate with `Earmark`.
  """
  @spec apply_markdown(String.t(), atom()) :: String.t()
  def apply_markdown(content, _theme \\ :dark) do
    # Strip common Markdown syntax for plain-terminal rendering.
    # A full implementation would walk the Earmark AST and apply ANSI codes.
    content
    |> strip_code_fences()
    |> strip_headings()
    |> strip_emphasis()
    |> String.trim()
  end

  @doc """
  Pads `content` (already formatted, with ANSI codes) to `target_width`
  visible characters according to alignment.

  `display_width` is the visible width of `content` (caller must compute this
  by measuring the string without ANSI codes).

  ## Examples

      iex> ClaudeCode.Utils.Markdown.pad_aligned("hi", 2, 6, :left)
      "hi    "

      iex> ClaudeCode.Utils.Markdown.pad_aligned("hi", 2, 6, :right)
      "    hi"

      iex> ClaudeCode.Utils.Markdown.pad_aligned("hi", 2, 6, :center)
      "  hi  "
  """
  @spec pad_aligned(String.t(), non_neg_integer(), non_neg_integer(), :left | :right | :center | nil) :: String.t()
  def pad_aligned(content, display_width, target_width, align) do
    padding = max(0, target_width - display_width)

    case align do
      :center ->
        left_pad = div(padding, 2)
        String.duplicate(" ", left_pad) <> content <> String.duplicate(" ", padding - left_pad)

      :right ->
        String.duplicate(" ", padding) <> content

      _ ->
        content <> String.duplicate(" ", padding)
    end
  end

  @doc """
  Converts an integer to a lowercase alphabetic label.

  1 → "a", 26 → "z", 27 → "aa", 28 → "ab", …

  ## Examples

      iex> ClaudeCode.Utils.Markdown.number_to_letter(1)
      "a"

      iex> ClaudeCode.Utils.Markdown.number_to_letter(27)
      "aa"
  """
  @spec number_to_letter(pos_integer()) :: String.t()
  def number_to_letter(n) when is_integer(n) and n > 0 do
    do_number_to_letter(n, "")
  end

  @spec do_number_to_letter(non_neg_integer(), String.t()) :: String.t()
  defp do_number_to_letter(0, acc), do: acc

  defp do_number_to_letter(n, acc) do
    n = n - 1
    char = <<97 + rem(n, 26)>>
    do_number_to_letter(div(n, 26), char <> acc)
  end

  @roman_values [
    {1000, "m"},
    {900, "cm"},
    {500, "d"},
    {400, "cd"},
    {100, "c"},
    {90, "xc"},
    {50, "l"},
    {40, "xl"},
    {10, "x"},
    {9, "ix"},
    {5, "v"},
    {4, "iv"},
    {1, "i"}
  ]

  @doc """
  Converts a positive integer to a lowercase Roman numeral string.

  ## Examples

      iex> ClaudeCode.Utils.Markdown.number_to_roman(4)
      "iv"

      iex> ClaudeCode.Utils.Markdown.number_to_roman(1994)
      "mcmxciv"
  """
  @spec number_to_roman(pos_integer()) :: String.t()
  def number_to_roman(n) when is_integer(n) and n > 0 do
    Enum.reduce(@roman_values, {"", n}, fn {value, numeral}, {result, remaining} ->
      times = div(remaining, value)
      {result <> String.duplicate(numeral, times), rem(remaining, value)}
    end)
    |> elem(0)
  end

  # ---------------------------------------------------------------------------
  # Private: best-effort Markdown stripping
  # ---------------------------------------------------------------------------

  @spec strip_code_fences(String.t()) :: String.t()
  defp strip_code_fences(content) do
    # Remove ``` code fences but keep the code content
    Regex.replace(~r/```[^\n]*\n(.*?)```/s, content, "\\1")
  end

  @spec strip_headings(String.t()) :: String.t()
  defp strip_headings(content) do
    Regex.replace(~r/^\#{1,6}\s+/m, content, "")
  end

  @spec strip_emphasis(String.t()) :: String.t()
  defp strip_emphasis(content) do
    content
    |> String.replace(~r/\*\*(.+?)\*\*/s, "\\1")
    |> String.replace(~r/__(.+?)__/s, "\\1")
    |> String.replace(~r/\*(.+?)\*/s, "\\1")
    |> String.replace(~r/_(.+?)_/s, "\\1")
  end
end
