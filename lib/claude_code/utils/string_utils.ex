defmodule ClaudeCode.Utils.StringUtils do
  @moduledoc """
  General string utility functions and a safe string accumulator.

  Ported from: src/utils/stringUtils.ts

  ## Overview

  Provides pure string helpers used across the codebase plus an
  `EndTruncatingAccumulator` struct for safely accumulating large outputs
  without blowing up memory.

  ## Key Functions

    * `escape_regex/1` — Escapes special regex characters.
    * `capitalize/1` — Uppercases the first character.
    * `plural/3` — Returns singular or plural form based on count.
    * `first_line_of/1` — Returns the first line without splitting.
    * `count_char/2` — Counts occurrences of a character.
    * `normalize_full_width_digits/1` — Converts zenkaku digits to ASCII.
    * `normalize_full_width_space/1` — Converts U+3000 to space.
    * `safe_join_lines/3` — Joins lines with truncation guard.
    * `truncate_to_lines/2` — Truncates to N lines with ellipsis.

  ## End-Truncating Accumulator

  `ClaudeCode.Utils.StringUtils.Accumulator` is a struct that appends data up
  to `max_size` characters, then stops accumulating.  Use it to capture shell
  output without risking OOM.
  """

  # ---------------------------------------------------------------------------
  # Pure helpers
  # ---------------------------------------------------------------------------

  @doc """
  Escapes special regex characters in `str` so it can be used as a literal
  pattern inside `Regex.compile/1` or `~r`.

  ## Examples

      iex> ClaudeCode.Utils.StringUtils.escape_regex("a.b")
      "a\\.b"
  """
  @spec escape_regex(String.t()) :: String.t()
  def escape_regex(str) when is_binary(str) do
    Regex.escape(str)
  end

  @doc """
  Uppercases the first character of `str`, leaving the rest unchanged.

  Unlike `String.capitalize/1`, this does NOT lowercase the remaining chars.

  ## Examples

      iex> ClaudeCode.Utils.StringUtils.capitalize("fooBar")
      "FooBar"
  """
  @spec capitalize(String.t()) :: String.t()
  def capitalize(""), do: ""

  def capitalize(str) when is_binary(str) do
    {head, tail} = String.split_at(str, 1)
    String.upcase(head) <> tail
  end

  @doc """
  Returns the singular or plural form of `word` based on `n`.

  ## Examples

      iex> ClaudeCode.Utils.StringUtils.plural(1, "file")
      "file"

      iex> ClaudeCode.Utils.StringUtils.plural(3, "file")
      "files"

      iex> ClaudeCode.Utils.StringUtils.plural(2, "entry", "entries")
      "entries"
  """
  @spec plural(number(), String.t(), String.t()) :: String.t()
  def plural(n, word, plural_word \\ nil) do
    default_plural = (plural_word || word <> "s")

    if n == 1, do: word, else: default_plural
  end

  @doc """
  Returns the first line of `s` without allocating a full split.

  ## Examples

      iex> ClaudeCode.Utils.StringUtils.first_line_of("hello\\nworld")
      "hello"

      iex> ClaudeCode.Utils.StringUtils.first_line_of("no newline")
      "no newline"
  """
  @spec first_line_of(String.t()) :: String.t()
  def first_line_of(s) when is_binary(s) do
    case :binary.match(s, "\n") do
      {pos, _} -> binary_part(s, 0, pos)
      :nomatch -> s
    end
  end

  @doc """
  Counts occurrences of `char` in `str`.

  ## Examples

      iex> ClaudeCode.Utils.StringUtils.count_char("hello world", "l")
      3
  """
  @spec count_char(String.t(), String.t()) :: non_neg_integer()
  def count_char(str, char) when is_binary(str) and is_binary(char) do
    str
    |> :binary.matches(char)
    |> length()
  end

  @doc """
  Converts full-width (zenkaku) digits to half-width ASCII digits.

  Useful for accepting input from Japanese/CJK IMEs.
  """
  @spec normalize_full_width_digits(String.t()) :: String.t()
  def normalize_full_width_digits(input) when is_binary(input) do
    input
    |> String.graphemes()
    |> Enum.map(fn ch ->
      cp = ch |> String.to_charlist() |> hd()

      if cp >= 0xFF10 and cp <= 0xFF19 do
        <<cp - 0xFEE0::utf8>>
      else
        ch
      end
    end)
    |> Enum.join()
  end

  @doc """
  Converts full-width (zenkaku) space (U+3000) to a regular space.
  """
  @spec normalize_full_width_space(String.t()) :: String.t()
  def normalize_full_width_space(input) when is_binary(input) do
    String.replace(input, "\u3000", " ")
  end

  @doc """
  Safely joins `lines` with `delimiter`, truncating with `"...[truncated]"`
  when the result would exceed `max_size` characters.

  ## Examples

      iex> ClaudeCode.Utils.StringUtils.safe_join_lines(["a", "b", "c"], ",", 5)
      "a,b,c"
  """
  @spec safe_join_lines([String.t()], String.t(), pos_integer()) :: String.t()
  def safe_join_lines(lines, delimiter \\ ",", max_size \\ 33_554_432) do
    truncation_marker = "...[truncated]"

    Enum.reduce_while(lines, "", fn line, result ->
      delimiter_to_add = if result == "", do: "", else: delimiter
      full_addition = delimiter_to_add <> line

      if String.length(result) + String.length(full_addition) <= max_size do
        {:cont, result <> full_addition}
      else
        remaining_space =
          max_size -
            String.length(result) -
            String.length(delimiter_to_add) -
            String.length(truncation_marker)

        truncated =
          if remaining_space > 0 do
            result <>
              delimiter_to_add <>
              String.slice(line, 0, remaining_space) <>
              truncation_marker
          else
            result <> truncation_marker
          end

        {:halt, truncated}
      end
    end)
  end

  @doc """
  Truncates `text` to at most `max_lines` lines, appending `"…"` when truncated.

  ## Examples

      iex> ClaudeCode.Utils.StringUtils.truncate_to_lines("a\\nb\\nc\\nd", 2)
      "a\\nb…"
  """
  @spec truncate_to_lines(String.t(), pos_integer()) :: String.t()
  def truncate_to_lines(text, max_lines) when is_binary(text) and is_integer(max_lines) do
    lines = String.split(text, "\n")

    if length(lines) <= max_lines do
      text
    else
      lines |> Enum.take(max_lines) |> Enum.join("\n") |> Kernel.<>("…")
    end
  end

  # ---------------------------------------------------------------------------
  # End-Truncating Accumulator
  # ---------------------------------------------------------------------------

  defmodule Accumulator do
    @moduledoc """
    A string accumulator that safely handles large outputs by stopping
    accumulation once a size limit is exceeded.

    ## Usage

        acc = ClaudeCode.Utils.StringUtils.Accumulator.new()
        acc = ClaudeCode.Utils.StringUtils.Accumulator.append(acc, "some data")
        ClaudeCode.Utils.StringUtils.Accumulator.to_string(acc)
    """

    @max_size 33_554_432  # 2^25 characters

    @enforce_keys []
    defstruct content: "",
              truncated: false,
              total_bytes_received: 0,
              max_size: @max_size

    @type t :: %__MODULE__{
            content: String.t(),
            truncated: boolean(),
            total_bytes_received: non_neg_integer(),
            max_size: pos_integer()
          }

    @doc """
    Creates a new accumulator with an optional max size.
    """
    @spec new(pos_integer()) :: t()
    def new(max_size \\ @max_size) do
      %__MODULE__{max_size: max_size}
    end

    @doc """
    Appends `data` to the accumulator.  Once `max_size` is reached, further
    data is silently dropped.
    """
    @spec append(t(), String.t() | binary()) :: t()
    def append(%__MODULE__{truncated: true, content: content, max_size: max_size} = acc, _data)
        when byte_size(content) >= max_size do
      acc
    end

    def append(%__MODULE__{} = acc, data) when is_binary(data) do
      len = String.length(data)
      total = acc.total_bytes_received + len

      if String.length(acc.content) + len > acc.max_size do
        remaining = acc.max_size - String.length(acc.content)

        content =
          if remaining > 0 do
            acc.content <> String.slice(data, 0, remaining)
          else
            acc.content
          end

        %{acc | content: content, truncated: true, total_bytes_received: total}
      else
        %{acc | content: acc.content <> data, total_bytes_received: total}
      end
    end

    @doc """
    Returns the accumulated string, appending a truncation notice when truncated.
    """
    @spec to_string(t()) :: String.t()
    def to_string(%__MODULE__{truncated: false, content: content}), do: content

    def to_string(%__MODULE__{truncated: true, content: content, total_bytes_received: total, max_size: max_size}) do
      truncated_bytes = total - max_size
      truncated_kb = div(truncated_bytes, 1024)
      content <> "\n... [output truncated - #{truncated_kb}KB removed]"
    end

    @doc """
    Clears all accumulated data and resets the accumulator.
    """
    @spec clear(t()) :: t()
    def clear(%__MODULE__{max_size: max_size}) do
      new(max_size)
    end
  end
end
