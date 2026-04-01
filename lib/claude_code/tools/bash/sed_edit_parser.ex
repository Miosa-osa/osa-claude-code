defmodule ClaudeCode.Tools.Bash.SedEditParser do
  @moduledoc """
  Parser for `sed -i` in-place substitution commands.

  Ported from: src/tools/BashTool/sedEditParser.ts

  Extracts structured edit information from a `sed` command so the UI can
  render a rich diff instead of an opaque shell command.  Only supports the
  canonical form:

      sed [-E|-r] -i[.bak] 's/PATTERN/REPLACEMENT/FLAGS' FILE

  Returns `nil` for any command that does not match this form exactly.

  ## Example

      iex> SedEditParser.parse("sed -i 's/foo/bar/g' file.txt")
      %{
        file_path: "file.txt",
        pattern: "foo",
        replacement: "bar",
        flags: "g",
        extended_regex: false
      }
  """

  @type sed_edit_info :: %{
          file_path: String.t(),
          pattern: String.t(),
          replacement: String.t(),
          flags: String.t(),
          extended_regex: boolean()
        }

  # ── BRE→ERE placeholder sentinels (null-byte sequences, never appear in user input) ──

  @backslash_ph "\x00BACKSLASH\x00"
  @plus_ph "\x00PLUS\x00"
  @question_ph "\x00QUESTION\x00"
  @pipe_ph "\x00PIPE\x00"
  @lparen_ph "\x00LPAREN\x00"
  @rparen_ph "\x00RPAREN\x00"

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Return `true` when `command` is a parseable `sed -i` substitution.
  """
  @spec is_sed_inplace_edit?(String.t()) :: boolean()
  def is_sed_inplace_edit?(command), do: parse(command) != nil

  @doc """
  Parse a `sed` in-place edit command.

  Returns a `sed_edit_info` map on success, `nil` otherwise.
  """
  @spec parse(String.t()) :: sed_edit_info() | nil
  def parse(command) do
    trimmed = String.trim(command)

    # Must start with "sed" followed by whitespace.
    case Regex.run(~r/^\s*sed\s+(.+)$/s, trimmed) do
      [_, rest] -> parse_sed_args(rest)
      _ -> nil
    end
  end

  @doc """
  Apply a parsed sed substitution to `content`, returning the modified string.

  This mirrors `applySedSubstitution` from the TypeScript source.
  """
  @spec apply_substitution(String.t(), sed_edit_info()) :: String.t()
  def apply_substitution(content, %{
        pattern: pattern,
        replacement: replacement,
        flags: flags,
        extended_regex: extended_regex
      }) do
    regex_flags =
      []
      |> then(fn f -> if String.contains?(flags, "g"), do: f, else: f end)
      |> then(fn f ->
        if String.contains?(flags, "i") or String.contains?(flags, "I"),
          do: [:caseless | f],
          else: f
      end)
      |> then(fn f ->
        if String.contains?(flags, "m") or String.contains?(flags, "M"),
          do: [:multiline | f],
          else: f
      end)

    js_pattern = convert_pattern(pattern, extended_regex)

    regex_opts = [:unicode | regex_flags]

    result_regex =
      case Regex.compile(js_pattern, Enum.join(Enum.map(regex_opts, &to_string/1), "")) do
        {:ok, r} -> r
        _ -> nil
      end

    if result_regex == nil do
      content
    else
      js_replacement = convert_replacement(replacement)
      global? = String.contains?(flags, "g")

      if global? do
        Regex.replace(result_regex, content, js_replacement)
      else
        Regex.replace(result_regex, content, js_replacement, global: false)
      end
    end
  end

  # ── Private: argument parser ─────────────────────────────────────────────

  defp parse_sed_args(args_str) do
    case tokenise(args_str) do
      {:ok, tokens} -> interpret_tokens(tokens)
      :error -> nil
    end
  end

  # Very minimal tokeniser: splits on unquoted whitespace, honouring single-
  # and double-quote escaping.  Returns {:ok, [token]} or :error on
  # unterminated quotes.
  defp tokenise(str) do
    do_tokenise(str, [], [], :unquoted)
  end

  defp do_tokenise("", acc_token, acc_tokens, :unquoted) do
    tokens =
      if acc_token == [] do
        Enum.reverse(acc_tokens)
      else
        Enum.reverse([Enum.reverse(acc_token) |> Enum.join() | acc_tokens])
      end

    {:ok, tokens}
  end

  defp do_tokenise("", _acc_token, _acc_tokens, _state), do: :error

  defp do_tokenise(<<c, rest::binary>>, acc_token, acc_tokens, :unquoted) do
    cond do
      c in [?\s, ?\t] ->
        if acc_token == [] do
          do_tokenise(rest, [], acc_tokens, :unquoted)
        else
          tok = Enum.reverse(acc_token) |> Enum.join()
          do_tokenise(rest, [], [tok | acc_tokens], :unquoted)
        end

      c == ?' ->
        do_tokenise(rest, acc_token, acc_tokens, :single_quote)

      c == ?" ->
        do_tokenise(rest, acc_token, acc_tokens, :double_quote)

      c == ?\\ ->
        case rest do
          <<next, rest2::binary>> ->
            do_tokenise(rest2, [<<next>> | acc_token], acc_tokens, :unquoted)

          "" ->
            :error
        end

      true ->
        do_tokenise(rest, [<<c>> | acc_token], acc_tokens, :unquoted)
    end
  end

  defp do_tokenise(<<c, rest::binary>>, acc_token, acc_tokens, :single_quote) do
    if c == ?' do
      do_tokenise(rest, acc_token, acc_tokens, :unquoted)
    else
      do_tokenise(rest, [<<c>> | acc_token], acc_tokens, :single_quote)
    end
  end

  defp do_tokenise(<<c, rest::binary>>, acc_token, acc_tokens, :double_quote) do
    cond do
      c == ?" -> do_tokenise(rest, acc_token, acc_tokens, :unquoted)
      c == ?\\ ->
        case rest do
          <<next, rest2::binary>> ->
            do_tokenise(rest2, [<<next>> | acc_token], acc_tokens, :double_quote)

          "" ->
            :error
        end

      true ->
        do_tokenise(rest, [<<c>> | acc_token], acc_tokens, :double_quote)
    end
  end

  # Walk through tokens, extracting flags, expression, and file path.
  defp interpret_tokens(tokens) do
    do_interpret(tokens, false, false, nil, nil)
  end

  defp do_interpret([], has_inplace, extended, expression, file_path) do
    if has_inplace and expression != nil and file_path != nil do
      parse_substitution(expression, file_path, extended)
    else
      nil
    end
  end

  defp do_interpret([arg | rest], has_inplace, extended, expression, file_path) do
    cond do
      # -i / --in-place (with optional backup suffix on next token)
      arg == "-i" or arg == "--in-place" ->
        {new_rest, _suffix} = consume_optional_backup_suffix(rest)
        do_interpret(new_rest, true, extended, expression, file_path)

      String.starts_with?(arg, "-i") ->
        # -i.bak inline
        do_interpret(rest, true, extended, expression, file_path)

      # Extended regex flags
      arg in ["-E", "-r", "--regexp-extended"] ->
        do_interpret(rest, has_inplace, true, expression, file_path)

      # -e EXPR / --expression=EXPR
      arg == "-e" or arg == "--expression" ->
        case rest do
          [expr | rest2] ->
            if expression == nil do
              do_interpret(rest2, has_inplace, extended, expr, file_path)
            else
              # Multiple expressions not supported
              nil
            end

          [] ->
            nil
        end

      String.starts_with?(arg, "--expression=") ->
        expr = String.slice(arg, String.length("--expression=")..-1//1)

        if expression == nil do
          do_interpret(rest, has_inplace, extended, expr, file_path)
        else
          nil
        end

      # Unknown flag
      String.starts_with?(arg, "-") ->
        nil

      # Non-flag argument: first = expression, second = file path
      expression == nil ->
        do_interpret(rest, has_inplace, extended, arg, file_path)

      file_path == nil ->
        do_interpret(rest, has_inplace, extended, expression, arg)

      # More than one file — not supported
      true ->
        nil
    end
  end

  # Consume the optional backup suffix that follows -i on macOS-style sed.
  # The suffix is consumed only when the next token is an empty string or
  # starts with a dot; otherwise we leave the token in place.
  defp consume_optional_backup_suffix([next | rest] = tokens) do
    if is_binary(next) and not String.starts_with?(next, "-") and
         (next == "" or String.starts_with?(next, ".")) do
      {rest, next}
    else
      {tokens, nil}
    end
  end

  defp consume_optional_backup_suffix([]), do: {[], nil}

  # Parse the substitution expression: s/PATTERN/REPLACEMENT/FLAGS
  defp parse_substitution(expression, file_path, extended_regex) do
    # Must start with s/
    unless String.starts_with?(expression, "s/") do
      return_nil()
    else
      rest = String.slice(expression, 2..-1//1)

      case extract_sed_parts(rest) do
        {pattern, replacement, flags} ->
          if Regex.match?(~r/^[gpimIM1-9]*$/, flags) do
            %{
              file_path: file_path,
              pattern: pattern,
              replacement: replacement,
              flags: flags,
              extended_regex: extended_regex
            }
          else
            nil
          end

        nil ->
          nil
      end
    end
  end

  # Extract pattern, replacement, and flags from the body of `s/…/…/…`.
  # Handles backslash-escaping of the delimiter.
  defp extract_sed_parts(str) do
    do_extract_sed_parts(str, :pattern, "", "", "")
  end

  defp do_extract_sed_parts("", :flags, pattern, replacement, flags) do
    {pattern, replacement, flags}
  end

  defp do_extract_sed_parts("", _state, _p, _r, _f), do: nil

  defp do_extract_sed_parts(<<c, rest::binary>>, state, pattern, replacement, flags) do
    cond do
      c == ?\\ ->
        case rest do
          <<next, rest2::binary>> ->
            escaped = <<c, next>>

            case state do
              :pattern ->
                do_extract_sed_parts(rest2, :pattern, pattern <> escaped, replacement, flags)

              :replacement ->
                do_extract_sed_parts(rest2, :replacement, pattern, replacement <> escaped, flags)

              :flags ->
                do_extract_sed_parts(rest2, :flags, pattern, replacement, flags <> escaped)
            end

          "" ->
            nil
        end

      c == ?/ ->
        case state do
          :pattern ->
            do_extract_sed_parts(rest, :replacement, pattern, replacement, flags)

          :replacement ->
            do_extract_sed_parts(rest, :flags, pattern, replacement, flags)

          :flags ->
            # Extra delimiter in flags
            nil
        end

      true ->
        char_str = <<c>>

        case state do
          :pattern ->
            do_extract_sed_parts(rest, :pattern, pattern <> char_str, replacement, flags)

          :replacement ->
            do_extract_sed_parts(rest, :replacement, pattern, replacement <> char_str, flags)

          :flags ->
            do_extract_sed_parts(rest, :flags, pattern, replacement, flags <> char_str)
        end
    end
  end

  defp return_nil, do: nil

  # ── Private: BRE→ERE pattern conversion ─────────────────────────────────

  # Convert a sed pattern to an Erlang/PCRE regex string.
  # When `extended_regex` is false (BRE mode), metacharacters have inverted
  # escaping compared to ERE/PCRE.
  defp convert_pattern(pattern, false = _bre) do
    pattern
    # Step 1: Protect literal backslashes
    |> String.replace("\\\\", @backslash_ph)
    # Step 2: Replace escaped BRE metacharacters → placeholders (will become unescaped)
    |> String.replace("\\+", @plus_ph)
    |> String.replace("\\?", @question_ph)
    |> String.replace("\\|", @pipe_ph)
    |> String.replace("\\(", @lparen_ph)
    |> String.replace("\\)", @rparen_ph)
    # Step 3: Escape unescaped BRE metacharacters (they are literal in BRE)
    |> String.replace("+", "\\+")
    |> String.replace("?", "\\?")
    |> String.replace("|", "\\|")
    |> String.replace("(", "\\(")
    |> String.replace(")", "\\)")
    # Step 4: Restore placeholders
    |> String.replace(@backslash_ph, "\\\\")
    |> String.replace(@plus_ph, "+")
    |> String.replace(@question_ph, "?")
    |> String.replace(@pipe_ph, "|")
    |> String.replace(@lparen_ph, "(")
    |> String.replace(@rparen_ph, ")")
    # Unescape \/ → /
    |> String.replace("\\/", "/")
  end

  defp convert_pattern(pattern, true = _ere) do
    String.replace(pattern, "\\/", "/")
  end

  # Convert sed replacement string to Elixir Regex.replace/3 replacement.
  # \n → newline, & → \\0 (full match), \& → literal &
  defp convert_replacement(replacement) do
    # Use a unique placeholder to avoid collision
    amp_ph = "\x00AMP\x00"

    replacement
    # Unescape \/  → /
    |> String.replace("\\/", "/")
    # Escape \& first
    |> String.replace("\\&", amp_ph)
    # & → \\0 (Elixir Regex replacement for full match)
    |> String.replace("&", "\\0")
    # Restore escaped ampersand
    |> String.replace(amp_ph, "&")
  end
end
