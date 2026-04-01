defmodule ClaudeCode.Vim.TextObjects do
  @moduledoc """
  Functions for finding text object boundaries.

  Ported from: src/vim/textObjects.ts

  Supports: `iw` / `aw` (word/WORD), `i"` / `a"` (quotes), `i(` / `a(`
  (parens), and all other bracket/quote pairs listed in `@pairs`.
  """

  # ── Delimiter pairs ────────────────────────────────────────────────────────

  @pairs %{
    "(" => {"(", ")"},
    ")" => {"(", ")"},
    "b" => {"(", ")"},
    "[" => {"[", "]"},
    "]" => {"[", "]"},
    "{" => {"{", "}"},
    "}" => {"{", "}"},
    "B" => {"{", "}"},
    "<" => {"<", ">"},
    ">" => {"<", ">"},
    ~S(") => {~S("), ~S(")},
    "'" => {"'", "'"},
    "`" => {"`", "`"}
  }

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "A text-object range as `{start, end}` byte offsets, or `nil`."
  @type text_object_range :: {non_neg_integer(), non_neg_integer()} | nil

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Find a text object at `offset` in `text`.

  Returns `{start, end}` offsets (exclusive end) or `nil` when no object is
  found.

  Mirrors `findTextObject` in `src/vim/textObjects.ts`.
  """
  @spec find_text_object(String.t(), non_neg_integer(), String.t(), boolean()) ::
          text_object_range()
  def find_text_object(text, offset, object_type, is_inner) do
    cond do
      object_type == "w" ->
        find_word_object(text, offset, is_inner, &vim_word_char?/1)

      object_type == "W" ->
        find_word_object(text, offset, is_inner, &(not vim_whitespace?(&1)))

      Map.has_key?(@pairs, object_type) ->
        {open, close} = @pairs[object_type]

        if open == close do
          find_quote_object(text, offset, open, is_inner)
        else
          find_bracket_object(text, offset, open, close, is_inner)
        end

      true ->
        nil
    end
  end

  # ── Private: word objects ──────────────────────────────────────────────────

  defp find_word_object(text, offset, is_inner, is_word_char_fn) do
    graphemes = String.graphemes(text)
    n = length(graphemes)

    # Find the grapheme index that contains `offset`.
    {grapheme_idx, _} =
      Enum.reduce_while(Enum.with_index(graphemes), {n - 1, 0}, fn {g, i}, {_best, pos} ->
        next_pos = pos + byte_size(g)
        if offset >= pos and offset < next_pos do
          {:halt, {i, pos}}
        else
          {:cont, {i, next_pos}}
        end
      end)

    char_at = fn idx -> Enum.at(graphemes, idx, "") end

    is_ws = fn idx -> vim_whitespace?(char_at.(idx)) end
    is_word = fn idx -> is_word_char_fn.(char_at.(idx)) end
    is_punct = fn idx -> vim_punctuation?(char_at.(idx)) end

    {start_idx, end_idx} =
      cond do
        is_word.(grapheme_idx) ->
          s = scan_left(grapheme_idx, is_word)
          e = scan_right(grapheme_idx, is_word, n)
          {s, e}

        is_ws.(grapheme_idx) ->
          s = scan_left(grapheme_idx, is_ws)
          e = scan_right(grapheme_idx, is_ws, n)
          # Whitespace objects always return as-is.
          {s, e}

        is_punct.(grapheme_idx) ->
          s = scan_left(grapheme_idx, is_punct)
          e = scan_right(grapheme_idx, is_punct, n)
          {s, e}

        true ->
          {grapheme_idx, grapheme_idx + 1}
      end

    # For "around" include surrounding whitespace.
    {start_idx, end_idx} =
      if not is_inner and not is_ws.(grapheme_idx) do
        if end_idx < n and is_ws.(end_idx) do
          e = scan_right(end_idx, is_ws, n)
          {start_idx, e}
        else
          s = scan_left_while(start_idx, is_ws)
          {s, end_idx}
        end
      else
        {start_idx, end_idx}
      end

    # Convert grapheme indices to byte offsets.
    start_off = grapheme_offset(graphemes, start_idx)
    end_off = grapheme_offset(graphemes, end_idx)
    {start_off, end_off}
  end

  defp scan_left(idx, pred_fn) do
    if idx > 0 and pred_fn.(idx - 1) do
      scan_left(idx - 1, pred_fn)
    else
      idx
    end
  end

  defp scan_left_while(idx, pred_fn) do
    if idx > 0 and pred_fn.(idx - 1) do
      scan_left_while(idx - 1, pred_fn)
    else
      idx
    end
  end

  defp scan_right(idx, pred_fn, n) do
    if idx < n and pred_fn.(idx) do
      scan_right(idx + 1, pred_fn, n)
    else
      idx
    end
  end

  defp grapheme_offset(graphemes, idx) do
    graphemes
    |> Enum.take(idx)
    |> Enum.reduce(0, fn g, acc -> acc + byte_size(g) end)
  end

  # ── Private: quote objects ─────────────────────────────────────────────────

  defp find_quote_object(text, offset, quote_char, is_inner) do
    line_start =
      case :binary.match(text, "\n", scope: {0, offset}) do
        {pos, 1} -> pos + 1
        :nomatch -> 0
        _ -> find_last_newline(text, offset) + 1
      end

    line_end =
      case :binary.match(text, "\n", scope: {offset, byte_size(text) - offset}) do
        {pos, _} -> pos
        :nomatch -> byte_size(text)
      end

    line = binary_part(text, line_start, line_end - line_start)
    pos_in_line = offset - line_start

    # Collect positions of the quote character in the line.
    positions =
      line
      |> String.graphemes()
      |> Enum.with_index()
      |> Enum.flat_map(fn {g, i} ->
        byte_off = grapheme_offset(String.graphemes(line), i)
        if g == quote_char, do: [byte_off], else: []
      end)

    # Pair quotes: 0-1, 2-3, 4-5, …
    result =
      positions
      |> Enum.chunk_every(2)
      |> Enum.find_value(fn
        [qs, qe] when qs <= pos_in_line and pos_in_line <= qe ->
          if is_inner do
            {line_start + qs + 1, line_start + qe}
          else
            {line_start + qs, line_start + qe + 1}
          end

        _ ->
          nil
      end)

    result
  end

  defp find_last_newline(text, offset) do
    sub = binary_part(text, 0, offset)
    case :binary.matches(sub, "\n") do
      [] -> -1
      matches -> elem(List.last(matches), 0)
    end
  end

  # ── Private: bracket objects ───────────────────────────────────────────────

  defp find_bracket_object(text, offset, open, close, is_inner) do
    # Search backwards for the opening delimiter.
    start =
      Enum.reduce_while(offset..0//-1, {-1, 0}, fn i, {_found, depth} ->
        ch = binary_part(text, i, 1)

        cond do
          ch == close and i != offset -> {:cont, {-1, depth + 1}}
          ch == open and depth == 0 -> {:halt, {i, 0}}
          ch == open -> {:cont, {-1, depth - 1}}
          true -> {:cont, {-1, depth}}
        end
      end)
      |> elem(0)

    if start == -1 do
      nil
    else
      # Search forwards for the closing delimiter.
      fin =
        Enum.reduce_while((start + 1)..(byte_size(text) - 1), {-1, 0}, fn i, {_found, depth} ->
          ch = binary_part(text, i, 1)

          cond do
            ch == open -> {:cont, {-1, depth + 1}}
            ch == close and depth == 0 -> {:halt, {i, 0}}
            ch == close -> {:cont, {-1, depth - 1}}
            true -> {:cont, {-1, depth}}
          end
        end)
        |> elem(0)

      if fin == -1 do
        nil
      else
        if is_inner, do: {start + 1, fin}, else: {start, fin + 1}
      end
    end
  end

  # ── Private: character classifiers ────────────────────────────────────────

  defp vim_whitespace?(ch), do: ch in [" ", "\t", "\n", "\r"]

  defp vim_word_char?(ch) do
    Regex.match?(~r/[0-9A-Za-z_]/, ch)
  end

  defp vim_punctuation?(ch) do
    not vim_whitespace?(ch) and not vim_word_char?(ch)
  end
end
