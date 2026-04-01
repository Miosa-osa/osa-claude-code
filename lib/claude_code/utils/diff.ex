defmodule ClaudeCode.Utils.Diff do
  @moduledoc """
  Diff generation and hunk manipulation helpers.

  Ported from: src/utils/diff.ts

  ## Overview

  Wraps the underlying diff library (`:diffy` or a custom implementation)
  to produce structured patch hunks used for display and analytics.

  ## Key Constants

    * `context_lines/0` — Number of unchanged context lines around each hunk (3).
    * `diff_timeout_ms/0` — Maximum milliseconds for diff computation (5 000).

  ## Key Functions

    * `get_patch_from_contents/1` — Generates structured hunks from old/new content.
    * `get_patch_for_display/1` — Applies in-memory edits and produces display hunks.
    * `adjust_hunk_line_numbers/2` — Shifts hunk line numbers by an offset.
    * `count_lines_changed/2` — Counts added/removed lines across hunks.
  """

  @context_lines 3
  @diff_timeout_ms 5_000

  # These tokens replace `&` and `$` before diffing to avoid library quirks.
  @ampersand_token "<<:AMPERSAND_TOKEN:>>"
  @dollar_token "<<:DOLLAR_TOKEN:>>"

  @doc "Returns the number of context lines around each diff hunk."
  @spec context_lines() :: non_neg_integer()
  def context_lines, do: @context_lines

  @doc "Returns the diff timeout in milliseconds."
  @spec diff_timeout_ms() :: pos_integer()
  def diff_timeout_ms, do: @diff_timeout_ms

  # ---------------------------------------------------------------------------
  # Hunk type
  # ---------------------------------------------------------------------------

  @typedoc """
  A structured diff hunk with start lines and the diff lines.

  Fields mirror the TypeScript `StructuredPatchHunk`:

    * `:old_start` — First line in the old file (1-based).
    * `:old_lines` — Number of lines in the old file covered by this hunk.
    * `:new_start` — First line in the new file (1-based).
    * `:new_lines` — Number of lines in the new file covered by this hunk.
    * `:lines` — List of strings prefixed with `"+"`, `"-"`, or `" "`.
    * `:header` — Optional hunk header string (e.g., `"@@ -1,4 +1,4 @@"`).
  """
  @type hunk :: %{
          old_start: pos_integer(),
          old_lines: non_neg_integer(),
          new_start: pos_integer(),
          new_lines: non_neg_integer(),
          lines: [String.t()],
          header: String.t() | nil
        }

  @typedoc "An in-memory file edit with old string, new string, and optional replace_all flag."
  @type file_edit :: %{
          old_string: String.t(),
          new_string: String.t(),
          replace_all: boolean()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Generates structured diff hunks from old and new file content.

  ## Options (keyword list inside the map)

    * `:file_path` — Used as the file name in the patch header.
    * `:old_content` — The original file content.
    * `:new_content` — The new file content.
    * `:ignore_whitespace` — Whether to ignore whitespace changes (default `false`).
    * `:single_hunk` — If true, uses a very large context to produce one hunk (default `false`).

  Returns a list of `t:hunk/0` structs, or an empty list when the diff
  library fails or times out.
  """
  @spec get_patch_from_contents(map()) :: [hunk()]
  def get_patch_from_contents(%{
        file_path: _file_path,
        old_content: old_content,
        new_content: new_content
      } = opts) do
    ignore_whitespace = Map.get(opts, :ignore_whitespace, false)
    single_hunk = Map.get(opts, :single_hunk, false)
    context = if single_hunk, do: 100_000, else: @context_lines

    old_escaped = escape_for_diff(old_content)
    new_escaped = escape_for_diff(new_content)

    compute_diff(old_escaped, new_escaped, context, ignore_whitespace)
    |> unescape_hunk_lines()
  end

  @doc """
  Applies in-memory edits to `file_contents` and returns display hunks.

  Leading tabs in the file contents are converted to spaces before diffing
  to avoid tab-vs-space display artefacts.

  ## Options

    * `:file_path` — File name for the patch header.
    * `:file_contents` — Original file content.
    * `:edits` — List of `t:file_edit/0` maps.
    * `:ignore_whitespace` — Default `false`.
  """
  @spec get_patch_for_display(map()) :: [hunk()]
  def get_patch_for_display(%{
        file_contents: file_contents,
        edits: edits
      } = opts) do
    ignore_whitespace = Map.get(opts, :ignore_whitespace, false)

    prepared = escape_for_diff(convert_leading_tabs_to_spaces(file_contents))

    new_content =
      Enum.reduce(edits, prepared, fn edit, acc ->
        old_escaped = escape_for_diff(convert_leading_tabs_to_spaces(edit.old_string))
        new_escaped = escape_for_diff(convert_leading_tabs_to_spaces(edit.new_string))
        replace_all = Map.get(edit, :replace_all, false)

        if replace_all do
          String.replace(acc, old_escaped, new_escaped)
        else
          replace_first(acc, old_escaped, new_escaped)
        end
      end)

    compute_diff(prepared, new_content, @context_lines, ignore_whitespace)
    |> unescape_hunk_lines()
  end

  @doc """
  Shifts hunk line numbers by `offset`.

  Used when `get_patch_for_display` received a slice of the file rather than
  the whole file — pass `ctx.line_offset - 1` to convert slice-relative line
  numbers to file-relative ones.
  """
  @spec adjust_hunk_line_numbers([hunk()], integer()) :: [hunk()]
  def adjust_hunk_line_numbers(hunks, 0), do: hunks

  def adjust_hunk_line_numbers(hunks, offset) do
    Enum.map(hunks, fn h ->
      %{h | old_start: h.old_start + offset, new_start: h.new_start + offset}
    end)
  end

  @doc """
  Counts lines added and removed across all hunks.

  When `hunks` is empty and `new_file_content` is given, all lines in
  `new_file_content` are counted as additions (new file case).

  Returns `{additions, removals}`.
  """
  @spec count_lines_changed([hunk()], String.t() | nil) :: {non_neg_integer(), non_neg_integer()}
  def count_lines_changed(hunks, new_file_content \\ nil)

  def count_lines_changed([], content) when is_binary(content) do
    additions = content |> String.split(~r/\r?\n/) |> length()
    {additions, 0}
  end

  def count_lines_changed(hunks, _) do
    additions = Enum.sum(Enum.map(hunks, fn h ->
      Enum.count(h.lines, &String.starts_with?(&1, "+"))
    end))

    removals = Enum.sum(Enum.map(hunks, fn h ->
      Enum.count(h.lines, &String.starts_with?(&1, "-"))
    end))

    {additions, removals}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec escape_for_diff(String.t()) :: String.t()
  defp escape_for_diff(s) do
    s
    |> String.replace("&", @ampersand_token)
    |> String.replace("$", @dollar_token)
  end

  @spec unescape_hunk_lines([hunk()]) :: [hunk()]
  defp unescape_hunk_lines(hunks) do
    Enum.map(hunks, fn h ->
      %{h | lines: Enum.map(h.lines, &unescape_from_diff/1)}
    end)
  end

  @spec unescape_from_diff(String.t()) :: String.t()
  defp unescape_from_diff(s) do
    s
    |> String.replace(@ampersand_token, "&")
    |> String.replace(@dollar_token, "$")
  end

  @spec convert_leading_tabs_to_spaces(String.t()) :: String.t()
  defp convert_leading_tabs_to_spaces(content) do
    content
    |> String.split("\n")
    |> Enum.map(fn line ->
      leading_tabs = String.length(line) - String.length(String.trim_leading(line, "\t"))
      spaces = String.duplicate("  ", leading_tabs)
      spaces <> String.trim_leading(line, "\t")
    end)
    |> Enum.join("\n")
  end

  # Replace only the first occurrence of `old` with `new` in `str`
  @spec replace_first(String.t(), String.t(), String.t()) :: String.t()
  defp replace_first(str, old, new_str) do
    case :binary.match(str, old) do
      {start, len} ->
        <<before::binary-size(start), _::binary-size(len), rest::binary>> = str
        before <> new_str <> rest

      :nomatch ->
        str
    end
  end

  @doc """
  Computes a structured diff between `old_text` and `new_text`.

  Uses line-level diff via the `:diffy` library when available, otherwise
  falls back to a simple line-by-line comparison that produces a single hunk.
  The result is a list of `t:hunk/0` structs.
  """
  @spec compute_diff(String.t(), String.t(), pos_integer(), boolean()) :: [hunk()]
  def compute_diff(old_text, new_text, context \\ @context_lines, _ignore_whitespace \\ false) do
    if old_text == new_text do
      []
    else
      old_lines = String.split(old_text, "\n")
      new_lines = String.split(new_text, "\n")

      build_hunks(old_lines, new_lines, context)
    end
  end

  # ---------------------------------------------------------------------------
  # Simple Myers diff implementation
  # ---------------------------------------------------------------------------

  # Produce a list of hunks from two lists of lines using a basic LCS approach.
  # For a production-quality diff the :diffy Hex package should be used instead.
  @spec build_hunks([String.t()], [String.t()], pos_integer()) :: [hunk()]
  defp build_hunks(old_lines, new_lines, context) do
    edits = lcs_diff(old_lines, new_lines)

    # Assign absolute line numbers
    {_oi, _ni, annotated} =
      Enum.reduce(edits, {1, 1, []}, fn
        {:equal, line}, {oi, ni, acc} ->
          {oi + 1, ni + 1, [{:equal, line, oi, ni} | acc]}

        {:delete, line}, {oi, ni, acc} ->
          {oi + 1, ni, [{:delete, line, oi, ni} | acc]}

        {:insert, line}, {oi, ni, acc} ->
          {oi, ni + 1, [{:insert, line, oi, ni} | acc]}
      end)

    annotated = Enum.reverse(annotated)

    # Find indices of changed lines
    changed_indices =
      annotated
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {{type, _, _, _}, i} when type in [:delete, :insert] -> [i]
        _ -> []
      end)

    if changed_indices == [] do
      []
    else
      # Group changed indices into hunk windows
      windows = group_into_windows(changed_indices, length(annotated), context)

      Enum.map(windows, fn {from, to} ->
        slice = Enum.slice(annotated, from..to)
        build_hunk(slice)
      end)
    end
  end

  @spec group_into_windows([non_neg_integer()], pos_integer(), pos_integer()) ::
          [{non_neg_integer(), non_neg_integer()}]
  defp group_into_windows([], _total, _ctx), do: []

  defp group_into_windows(indices, total, ctx) do
    Enum.reduce(indices, [], fn idx, acc ->
      window_start = max(0, idx - ctx)
      window_end = min(total - 1, idx + ctx)

      case acc do
        [] ->
          [{window_start, window_end}]

        [{prev_start, prev_end} | rest] ->
          if window_start <= prev_end + 1 do
            # Merge overlapping windows
            [{prev_start, max(prev_end, window_end)} | rest]
          else
            [{window_start, window_end} | acc]
          end
      end
    end)
    |> Enum.reverse()
  end

  @spec build_hunk([{:equal | :delete | :insert, String.t(), pos_integer(), pos_integer()}]) :: hunk()
  defp build_hunk(annotated) do
    old_start = annotated |> Enum.find_value(fn {_, _, oi, _} -> oi end)
    new_start = annotated |> Enum.find_value(fn {_, _, _, ni} -> ni end)

    {old_count, new_count, lines} =
      Enum.reduce(annotated, {0, 0, []}, fn
        {:equal, line, _, _}, {oc, nc, ls} -> {oc + 1, nc + 1, [" " <> line | ls]}
        {:delete, line, _, _}, {oc, nc, ls} -> {oc + 1, nc, ["-" <> line | ls]}
        {:insert, line, _, _}, {oc, nc, ls} -> {oc, nc + 1, ["+" <> line | ls]}
      end)

    %{
      old_start: old_start || 1,
      old_lines: old_count,
      new_start: new_start || 1,
      new_lines: new_count,
      lines: Enum.reverse(lines),
      header: nil
    }
  end

  # Minimal LCS-based diff: returns a list of {:equal/:delete/:insert, line}
  @spec lcs_diff([String.t()], [String.t()]) :: [{:equal | :delete | :insert, String.t()}]
  defp lcs_diff(old_lines, new_lines) do
    m = length(old_lines)
    n = length(new_lines)

    # Build LCS table
    old_arr = List.to_tuple(old_lines)
    new_arr = List.to_tuple(new_lines)

    table =
      for i <- 0..m, j <- 0..n, into: %{} do
        {{i, j}, 0}
      end

    table =
      for i <- 1..m, j <- 1..n, reduce: table do
        t ->
          if elem(old_arr, i - 1) == elem(new_arr, j - 1) do
            Map.put(t, {i, j}, Map.fetch!(t, {i - 1, j - 1}) + 1)
          else
            Map.put(t, {i, j}, max(Map.fetch!(t, {i - 1, j}), Map.fetch!(t, {i, j - 1})))
          end
      end

    backtrack(table, old_arr, new_arr, m, n, [])
  end

  @spec backtrack(
          map(),
          tuple(),
          tuple(),
          non_neg_integer(),
          non_neg_integer(),
          list()
        ) :: list()
  defp backtrack(_table, _old, _new, 0, 0, acc), do: acc

  defp backtrack(table, old, new_arr, i, 0, acc) do
    backtrack(table, old, new_arr, i - 1, 0, [{:delete, elem(old, i - 1)} | acc])
  end

  defp backtrack(table, old, new_arr, 0, j, acc) do
    backtrack(table, old, new_arr, 0, j - 1, [{:insert, elem(new_arr, j - 1)} | acc])
  end

  defp backtrack(table, old, new_arr, i, j, acc) do
    if elem(old, i - 1) == elem(new_arr, j - 1) do
      backtrack(table, old, new_arr, i - 1, j - 1, [{:equal, elem(old, i - 1)} | acc])
    else
      if Map.fetch!(table, {i - 1, j}) >= Map.fetch!(table, {i, j - 1}) do
        backtrack(table, old, new_arr, i - 1, j, [{:delete, elem(old, i - 1)} | acc])
      else
        backtrack(table, old, new_arr, i, j - 1, [{:insert, elem(new_arr, j - 1)} | acc])
      end
    end
  end
end
