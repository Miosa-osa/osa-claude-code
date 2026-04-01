defmodule ClaudeCode.Utils.Git.GitConfigParser do
  @moduledoc """
  Lightweight parser for `.git/config` files.

  Ported from: src/utils/git/gitConfigParser.ts

  Verified against git's config.c:

    - Section names: case-insensitive, alphanumeric + hyphen
    - Subsection names (quoted): case-sensitive, backslash escapes (`\\` and `\"`)
    - Key names: case-insensitive, alphanumeric + hyphen
    - Values: optional quoting, inline comments (`#` or `;`), backslash escapes

  ## Public API

    * `parse_git_config_value/4` — read a value from a `.git/config` file on disk
    * `parse_config_string/4`    — parse a value from an in-memory config string
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Parse a single value from a `.git/config` file.

  Reads `<git_dir>/config` and returns the first value matching
  `[section "subsection"] key = value`. Pass `nil` for `subsection` to match
  simple sections (`[section]`).

  Returns `{:ok, value}` when found, `{:error, :not_found}` when the key is
  absent, or `{:error, reason}` when the file cannot be read.
  """
  @spec parse_git_config_value(String.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, String.t()} | {:error, :not_found | term()}
  def parse_git_config_value(git_dir, section, subsection, key) do
    config_path = Path.join(git_dir, "config")

    case File.read(config_path) do
      {:ok, contents} ->
        case parse_config_string(contents, section, subsection, key) do
          nil -> {:error, :not_found}
          value -> {:ok, value}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Parse a config value from an in-memory config string.

  Returns the first matching string value, or `nil` when not found.
  Exported primarily for testing.
  """
  @spec parse_config_string(String.t(), String.t(), String.t() | nil, String.t()) ::
          String.t() | nil
  def parse_config_string(config, section, subsection, key) do
    section_lower = String.downcase(section)
    key_lower = String.downcase(key)
    lines = String.split(config, "\n")

    Enum.reduce_while(lines, false, fn line, in_section ->
      trimmed = String.trim(line)

      cond do
        # Skip blank lines and comment-only lines
        trimmed == "" or String.starts_with?(trimmed, "#") or
            String.starts_with?(trimmed, ";") ->
          {:cont, in_section}

        # Section header
        String.starts_with?(trimmed, "[") ->
          {:cont, matches_section_header?(trimmed, section_lower, subsection)}

        # Key-value line inside the matching section
        in_section ->
          case parse_key_value(trimmed) do
            {k, v} when k == key_lower -> {:halt, v}
            _ -> {:cont, in_section}
          end

        true ->
          {:cont, in_section}
      end
    end)
    |> case do
      # reduce_while returned the accumulated value (boolean) — key not found
      result when is_boolean(result) -> nil
      value -> value
    end
  end

  # ---------------------------------------------------------------------------
  # Private: section header matching
  # ---------------------------------------------------------------------------

  # Returns true when `line` (which starts with `[`) matches section/subsection.
  # Section comparison is case-insensitive; subsection is case-sensitive.
  defp matches_section_header?(line, section_lower, subsection) do
    # Skip the opening `[`
    rest = String.slice(line, 1, String.length(line) - 1)

    # Read section name up to `]`, space, tab, or `"`
    {found_section, rest} = read_section_name(rest)

    if String.downcase(found_section) != section_lower do
      false
    else
      if subsection == nil do
        # Simple section: next char must be `]`
        String.starts_with?(rest, "]")
      else
        # Skip whitespace before the subsection quote
        rest = String.trim_leading(rest, " \t")

        if not String.starts_with?(rest, "\"") do
          false
        else
          # Skip opening quote and read subsection name
          rest = String.slice(rest, 1, String.length(rest) - 1)
          {found_sub, rest} = read_subsection(rest)

          # Must have closing `"` followed by `]`
          String.starts_with?(rest, "\"]") and found_sub == subsection
        end
      end
    end
  end

  defp read_section_name(s) do
    {name, rest} =
      Enum.reduce_while(String.graphemes(s), {"", s}, fn ch, {acc, rem} ->
        if ch in ["]", " ", "\t", "\""] do
          {:halt, {acc, rem}}
        else
          {:cont, {acc <> ch, String.slice(rem, 1, String.length(rem))}}
        end
      end)

    # When reduce_while exits via halt the accumulator holds the partial name;
    # `rest` is what remains in `rem`
    {name, rest}
  end

  defp read_subsection(s) do
    graphemes = String.graphemes(s)
    do_read_subsection(graphemes, "")
  end

  defp do_read_subsection([], acc), do: {acc, ""}
  defp do_read_subsection(["\"" | rest], acc), do: {acc, "\"" <> Enum.join(rest)}

  defp do_read_subsection(["\\" | [next | rest]], acc) do
    # Git subsection escapes: `\\` and `\"` only; others drop the backslash
    char =
      case next do
        "\\" -> "\\"
        "\"" -> "\""
        other -> other
      end

    do_read_subsection(rest, acc <> char)
  end

  defp do_read_subsection([ch | rest], acc) do
    do_read_subsection(rest, acc <> ch)
  end

  # ---------------------------------------------------------------------------
  # Private: key-value parsing
  # ---------------------------------------------------------------------------

  # Returns `{lowercase_key, value}` or `nil` for non-key lines.
  defp parse_key_value(line) do
    graphemes = String.graphemes(line)

    case read_key(graphemes, "") do
      {key, rest} when key != "" ->
        rest = Enum.drop_while(rest, &(&1 in [" ", "\t"]))

        case rest do
          ["=" | after_eq] ->
            after_eq = Enum.drop_while(after_eq, &(&1 in [" ", "\t"]))
            value = parse_value(after_eq, false, "")
            {String.downcase(key), value}

          _ ->
            # Boolean key (no value) — not relevant for our use-cases
            nil
        end

      _ ->
        nil
    end
  end

  defp read_key([], acc), do: {acc, []}

  defp read_key([ch | rest], acc) do
    if key_char?(ch) do
      read_key(rest, acc <> ch)
    else
      {acc, [ch | rest]}
    end
  end

  defp key_char?(ch) do
    (ch >= "a" and ch <= "z") or
      (ch >= "A" and ch <= "Z") or
      (ch >= "0" and ch <= "9") or
      ch == "-"
  end

  # Parse config value: handles quoting, escape sequences, inline comments.
  defp parse_value([], _in_quote, acc), do: trim_trailing_whitespace(acc)
  defp parse_value(["\"" | rest], in_quote, acc), do: parse_value(rest, !in_quote, acc)

  defp parse_value([ch | rest], false, acc) when ch in ["#", ";"] do
    trim_trailing_whitespace(acc)
  end

  defp parse_value(["\\" | [next | rest]], in_quote, acc) do
    char =
      if in_quote do
        case next do
          "n" -> "\n"
          "t" -> "\t"
          "b" -> "\b"
          "\"" -> "\""
          "\\" -> "\\"
          other -> other
        end
      else
        case next do
          "\\" -> "\\"
          other -> other
        end
      end

    parse_value(rest, in_quote, acc <> char)
  end

  defp parse_value([ch | rest], in_quote, acc) do
    parse_value(rest, in_quote, acc <> ch)
  end

  defp trim_trailing_whitespace(s) do
    String.trim_trailing(s, " \t")
    |> String.replace_trailing("\t", "")
  end
end
