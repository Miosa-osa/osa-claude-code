defmodule ClaudeCode.Tools.FileEdit.QuoteStyle do
  @moduledoc """
  Curly-quote style preservation for file edits.

  Ported from: src/tools/FileEditTool/utils.ts
  (`preserveQuoteStyle`, `applyCurlyDoubleQuotes`, `applyCurlySingleQuotes`)

  When the model locates the `old_string` via quote normalisation (the file
  uses "smart" curly quotes but the model outputs straight ASCII quotes), we
  apply the same curly-quote style to `new_string` so the edit preserves the
  file's typographic conventions.

  ## Heuristic

  A quote character is considered an *opening* quote when it is:
  - At the very start of the string, OR
  - Preceded by whitespace, `(`, `[`, `{`, an em dash (`—`), or an en dash
    (`–`).

  In all other positions the character is treated as a *closing* quote.
  Single quotes between two word characters are treated as apostrophes in
  contractions (e.g. "don't") and receive a RIGHT single curly quote.

  ## Usage

      iex> QuoteStyle.preserve("He said \\"hello\\"", "He said \\u201chello\\u201d", "She said \\"hi\\"")
      "She said \\u201chi\\u201d"
  """

  # Smart quote codepoints
  @left_single  "\u2018"   # '
  @right_single "\u2019"   # '
  @left_double  "\u201C"   # "
  @right_double "\u201D"   # "

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Apply the curly-quote style of `actual_old_string` (the text as it appears
  in the file) to `new_string` (the replacement supplied by the model).

  Returns `new_string` unchanged when:
  - `old_string` and `actual_old_string` are identical (no normalisation
    was needed), OR
  - `actual_old_string` contains neither curly double nor curly single quotes.
  """
  @spec preserve(String.t(), String.t(), String.t()) :: String.t()
  def preserve(old_string, actual_old_string, new_string) do
    if old_string == actual_old_string do
      new_string
    else
      has_double = String.contains?(actual_old_string, @left_double) or
                   String.contains?(actual_old_string, @right_double)
      has_single = String.contains?(actual_old_string, @left_single) or
                   String.contains?(actual_old_string, @right_single)

      if not has_double and not has_single do
        new_string
      else
        new_string
        |> then(fn s -> if has_double, do: apply_curly_double(s), else: s end)
        |> then(fn s -> if has_single, do: apply_curly_single(s), else: s end)
      end
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────

  defp apply_curly_double(str) do
    chars = String.graphemes(str)

    chars
    |> Enum.with_index()
    |> Enum.map(fn {char, i} ->
      if char == "\"" do
        if opening_context?(chars, i), do: @left_double, else: @right_double
      else
        char
      end
    end)
    |> Enum.join()
  end

  defp apply_curly_single(str) do
    chars = String.graphemes(str)

    chars
    |> Enum.with_index()
    |> Enum.map(fn {char, i} ->
      if char == "'" do
        prev = if i > 0, do: Enum.at(chars, i - 1), else: nil
        next = if i < length(chars) - 1, do: Enum.at(chars, i + 1), else: nil

        prev_is_letter = prev != nil and String.match?(prev, ~r/\p{L}/u)
        next_is_letter = next != nil and String.match?(next, ~r/\p{L}/u)

        if prev_is_letter and next_is_letter do
          # Contraction apostrophe: "don't", "it's" → right single curly quote
          @right_single
        else
          if opening_context?(chars, i), do: @left_single, else: @right_single
        end
      else
        char
      end
    end)
    |> Enum.join()
  end

  # Determine whether position `i` in `chars` is an opening-quote context.
  # Opening when: at start, or preceded by space, tab, newline, CR, or
  # opening bracket / em-dash / en-dash.
  @opening_preceders [" ", "\t", "\n", "\r", "(", "[", "{", "\u2014", "\u2013"]

  defp opening_context?(_chars, 0), do: true

  defp opening_context?(chars, i) do
    prev = Enum.at(chars, i - 1)
    prev in @opening_preceders
  end
end
