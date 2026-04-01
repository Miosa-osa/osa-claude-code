defmodule ClaudeCode.Utils.Terminal do
  @moduledoc """
  Terminal content truncation and rendering helpers.

  Ported from: src/utils/terminal.ts

  ## Overview

  Provides `render_truncated_content/3` for line-based truncation of terminal
  output, and `is_output_line_truncated/1` for a fast pre-check.

  Long lines are visually wrapped at `terminal_width - 10` characters before
  the line count is evaluated.  When more than 3 lines would be displayed the
  content is truncated and a `… +N lines` hint is appended.

  As an optimisation, only the first `max_lines * wrap_width * 4` bytes of
  very large outputs are fed through the wrapping logic.

  ## Key Functions

    * `render_truncated_content/3` — Truncate and format terminal output.
    * `is_output_line_truncated/1` — Quick check without full rendering.
  """

  @max_lines_to_show 3
  @padding_to_prevent_overflow 10

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Renders `content` with line-based truncation for terminal display.

  Wraps long lines at `terminal_width - 10` columns (minimum 10), then
  truncates to `#{@max_lines_to_show}` visible lines.  When additional lines
  are hidden, appends a `… +N lines` hint (unless `suppress_expand_hint` is
  `true`).

  ## Parameters

    * `content` — The raw string to render.
    * `terminal_width` — Width of the terminal in columns.
    * `suppress_expand_hint` — When `true`, omits the expand hint.

  ## Examples

      iex> alias ClaudeCode.Utils.Terminal
      iex> single = "hello"
      iex> Terminal.render_truncated_content(single, 80) == single
      true
  """
  @spec render_truncated_content(String.t(), non_neg_integer(), boolean()) :: String.t()
  def render_truncated_content(content, terminal_width, suppress_expand_hint \\ false)
      when is_binary(content) and is_integer(terminal_width) do
    trimmed = String.trim_trailing(content)

    if trimmed == "" do
      ""
    else
      wrap_width = max(terminal_width - @padding_to_prevent_overflow, 10)

      # Avoid wrapping the entire content for huge outputs.
      max_chars = @max_lines_to_show * wrap_width * 4
      pre_truncated = String.length(trimmed) > max_chars

      content_for_wrapping =
        if pre_truncated do
          String.slice(trimmed, 0, max_chars)
        else
          trimmed
        end

      {above_the_fold, remaining_lines} = wrap_text(content_for_wrapping, wrap_width)

      estimated_remaining =
        if pre_truncated do
          max(
            remaining_lines,
            ceil(String.length(trimmed) / wrap_width) - @max_lines_to_show
          )
        else
          remaining_lines
        end

      hint =
        if estimated_remaining > 0 do
          suffix = if suppress_expand_hint, do: "", else: " (ctrl+o to expand)"
          "\e[2m… +#{estimated_remaining} lines#{suffix}\e[0m"
        else
          ""
        end

      [above_the_fold, hint]
      |> Enum.filter(&(&1 != ""))
      |> Enum.join("\n")
    end
  end

  @doc """
  Returns true when `render_truncated_content/3` would truncate `content`.

  Uses a fast raw newline count rather than full wrapping — may return false
  for a single very long line that wraps past 3 visual rows.
  """
  @spec is_output_line_truncated(String.t()) :: boolean()
  def is_output_line_truncated(content) when is_binary(content) do
    # Need more than MAX_LINES_TO_SHOW newlines for truncation.
    # The +1 accounts for wrapText showing an extra line when remaining == 1.
    count_newlines_up_to(content, @max_lines_to_show + 1) > @max_lines_to_show
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  # Wraps `text` at `wrap_width` visible characters per line and returns
  # `{above_the_fold_string, remaining_line_count}`.
  @spec wrap_text(String.t(), pos_integer()) :: {String.t(), non_neg_integer()}
  defp wrap_text(text, wrap_width) do
    lines =
      text
      |> String.split("\n")
      |> Enum.flat_map(fn line ->
        trimmed = String.trim_trailing(line)
        visible_width = visible_length(trimmed)

        if visible_width <= wrap_width do
          [trimmed]
        else
          # Split long lines into wrap_width-sized chunks
          chunk_line(trimmed, wrap_width, visible_width)
        end
      end)

    remaining = length(lines) - @max_lines_to_show

    # If only 1 line remains beyond the fold, show it directly.
    if remaining == 1 do
      above = lines |> Enum.take(@max_lines_to_show + 1) |> Enum.join("\n") |> String.trim_trailing()
      {above, 0}
    else
      above = lines |> Enum.take(@max_lines_to_show) |> Enum.join("\n") |> String.trim_trailing()
      {above, max(0, remaining)}
    end
  end

  # Splits `line` into chunks of at most `wrap_width` visible characters.
  # This is an approximation that counts UTF-8 codepoints (not grapheme clusters).
  # For ANSI-escaped text this is imprecise, but adequate for the truncation hint.
  @spec chunk_line(String.t(), pos_integer(), non_neg_integer()) :: [String.t()]
  defp chunk_line(line, wrap_width, _visible_width) do
    # Strip ANSI for length calculation but keep original for display
    graphemes = String.graphemes(line)
    chunk_graphemes(graphemes, wrap_width, [], [], 0)
  end

  @spec chunk_graphemes([String.t()], pos_integer(), [String.t()], [[String.t()]], non_neg_integer()) :: [
          String.t()
        ]
  defp chunk_graphemes([], _width, current_chunk, acc, _pos) do
    if current_chunk == [] do
      Enum.reverse(acc)
    else
      Enum.reverse([Enum.reverse(current_chunk) |> IO.iodata_to_binary() | acc])
    end
  end

  defp chunk_graphemes([g | rest], width, current_chunk, acc, pos) do
    if pos >= width do
      chunk = current_chunk |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim_trailing()
      chunk_graphemes([g | rest], width, [], [chunk | acc], 0)
    else
      chunk_graphemes(rest, width, [g | current_chunk], acc, pos + 1)
    end
  end

  # Counts visible characters in a string, ignoring ANSI escape sequences.
  @spec visible_length(String.t()) :: non_neg_integer()
  defp visible_length(str) do
    str
    |> String.replace(~r/\e\[[0-9;]*m/, "")
    |> String.length()
  end

  # Counts newlines in `str` up to `limit`.  Stops early as an optimization.
  @spec count_newlines_up_to(String.t(), non_neg_integer()) :: non_neg_integer()
  defp count_newlines_up_to(str, limit) do
    count_newlines_up_to(str, 0, 0, limit)
  end

  defp count_newlines_up_to(_str, _pos, count, limit) when count >= limit, do: count

  defp count_newlines_up_to(str, pos, count, limit) do
    case :binary.match(str, "\n", scope: {pos, byte_size(str) - pos}) do
      {found_pos, 1} ->
        count_newlines_up_to(str, found_pos + 1, count + 1, limit)

      :nomatch ->
        count
    end
  end
end
