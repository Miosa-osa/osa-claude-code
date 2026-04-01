defmodule ClaudeCode.Utils.Bash.ShellQuote do
  @moduledoc """
  Safe wrappers for shell command quoting and parsing.

  Ported from `src/utils/bash/shellQuote.ts`.

  Provides:
  * `try_parse_shell_command/2` — tokenize a shell command string
  * `try_quote_shell_args/1` — shell-quote a list of arguments
  * `has_malformed_tokens/2` — detect parser differentials / injection attacks
  * `has_shell_quote_single_quote_bug/1` — detect backslash-in-single-quote bug
  * `quote/1` — shell-quote args, falling back gracefully on failure

  ## Implementation note

  The TypeScript source delegates to the `shell-quote` npm package. The Elixir
  port implements equivalent logic directly:

  * Tokenization uses a simple bash-aware state machine (single-pass).
  * Quoting escapes each argument with single-quotes.
  * Malformed token detection mirrors the JS `hasMalformedTokens` check.

  For maximum compatibility with the TypeScript semantics, this module treats
  shell parsing as best-effort and never crashes — all functions return tagged
  tuples or boolean values.
  """

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type parse_entry :: String.t() | {:op, String.t()} | {:comment, String.t()}

  @type shell_parse_result ::
          {:ok, [parse_entry()]}
          | {:error, String.t()}

  @type shell_quote_result ::
          {:ok, String.t()}
          | {:error, String.t()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Tokenize a shell command string.

  Returns `{:ok, tokens}` where each token is either:
  * a plain string (word / argument)
  * `{:op, operator}` (shell operator like `|`, `&&`, `;`, `>`)
  * `{:comment, text}` (comment starting with `#`)

  On parse error returns `{:error, reason}`.

  The optional `env` map is used to resolve `$VAR` references during
  tokenization (pass `fn name -> "$\#{name}" end` to preserve variables as-is).
  """
  @spec try_parse_shell_command(String.t(), (String.t() -> String.t()) | nil) ::
          shell_parse_result()
  def try_parse_shell_command(cmd, env_fn \\ nil) do
    try do
      tokens = tokenize(cmd, env_fn)
      {:ok, tokens}
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  @doc """
  Shell-quote a list of arguments.

  Each argument is validated and converted to a safely-quoted string.
  Returns `{:ok, quoted_string}` or `{:error, reason}`.
  """
  @spec try_quote_shell_args([term()]) :: shell_quote_result()
  def try_quote_shell_args(args) do
    try do
      validated =
        args
        |> Enum.with_index()
        |> Enum.map(fn {arg, index} ->
          cond do
            is_nil(arg) -> "nil"
            is_binary(arg) -> arg
            is_integer(arg) -> Integer.to_string(arg)
            is_float(arg) -> Float.to_string(arg)
            is_boolean(arg) -> to_string(arg)
            is_map(arg) or is_list(arg) ->
              raise "Cannot quote argument at index #{index}: object values are not supported"
            true ->
              raise "Cannot quote argument at index #{index}: unsupported type"
          end
        end)

      quoted = quote_args(validated)
      {:ok, quoted}
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  @doc """
  Detect malformed tokens that indicate shell-quote misinterpretation.

  Checks for:
  * Unterminated quotes (odd parity of `"` or `'`)
  * Unbalanced braces, parentheses, or square brackets in tokens
  * Odd number of unescaped quotes within a token
  """
  @spec has_malformed_tokens(String.t(), [parse_entry()]) :: boolean()
  def has_malformed_tokens(command, parsed) do
    # Check for unterminated quotes in the original command
    quote_state = count_quote_parity(command)

    if quote_state.double_count |> rem(2) != 0 or quote_state.single_count |> rem(2) != 0 do
      true
    else
      Enum.any?(parsed, fn entry ->
        case entry do
          text when is_binary(text) ->
            unbalanced_braces?(text) or
              unbalanced_parens?(text) or
              unbalanced_brackets?(text) or
              odd_unescaped_quotes?(text)

          _ ->
            false
        end
      end)
    end
  end

  @doc """
  Detect the backslash-inside-single-quote bug that shell-quote has.

  In bash, single quotes preserve ALL characters literally — backslash has no
  special meaning. But shell-quote incorrectly treats `\\` as an escape character
  inside single quotes, causing `'\\' payload '\\'` to hide payload from security
  checks.

  Returns `true` if the command contains patterns that exploit this bug.
  """
  @spec has_shell_quote_single_quote_bug(String.t()) :: boolean()
  def has_shell_quote_single_quote_bug(command) do
    do_detect_sq_bug(command, 0, false, false)
  end

  @doc """
  Shell-quote a list of arguments, falling back gracefully on error.

  Converts all argument types to strings (maps/lists become their inspect
  representation). Raises only if no safe fallback exists.
  """
  @spec quote([term()]) :: String.t()
  def quote(args) do
    case try_quote_shell_args(args) do
      {:ok, quoted} ->
        quoted

      {:error, _} ->
        # Fallback: convert all to strings
        string_args =
          Enum.map(args, fn arg ->
            cond do
              is_nil(arg) -> "nil"
              is_binary(arg) -> arg
              is_integer(arg) -> Integer.to_string(arg)
              is_float(arg) -> Float.to_string(arg)
              is_boolean(arg) -> to_string(arg)
              true -> inspect(arg)
            end
          end)

        quote_args(string_args)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: tokenizer
  # ---------------------------------------------------------------------------

  # A minimal bash tokenizer that handles:
  # - Single-quoted strings (no escapes)
  # - Double-quoted strings (backslash-escapes $`"\)
  # - Shell operators: | || & && ; ;; > >> < << >&
  # - Variable expansion: $VAR, ${VAR}, $(...)
  # - Comments: # to end-of-line

  defp tokenize(cmd, env_fn) do
    do_tokenize(cmd, 0, String.length(cmd), [], nil, env_fn)
  end

  defp do_tokenize(cmd, i, len, tokens, current, env_fn) when i >= len do
    if current != nil and current != "" do
      Enum.reverse([current | tokens])
    else
      Enum.reverse(tokens)
    end
  end

  defp do_tokenize(cmd, i, len, tokens, current, env_fn) do
    c = String.at(cmd, i)

    cond do
      # Newline — separator
      c == "\n" ->
        tokens = if current, do: [current | tokens], else: tokens
        tokens = [{:op, "\n"} | tokens]
        do_tokenize(cmd, i + 1, len, tokens, nil, env_fn)

      # Comment
      c == "#" and is_nil(current) ->
        {comment, new_i} = scan_to_end_of_line(cmd, i + 1, len)
        do_tokenize(cmd, new_i, len, [{:comment, comment} | tokens], nil, env_fn)

      # Single-quoted string
      c == "'" ->
        {content, new_i} = scan_single_quoted(cmd, i + 1, len)
        new_current = (current || "") <> content
        do_tokenize(cmd, new_i, len, tokens, new_current, env_fn)

      # Double-quoted string
      c == "\"" ->
        {content, new_i} = scan_double_quoted(cmd, i + 1, len, env_fn)
        new_current = (current || "") <> content
        do_tokenize(cmd, new_i, len, tokens, new_current, env_fn)

      # Backslash escape
      c == "\\" ->
        next = String.at(cmd, i + 1)

        if next == "\n" do
          # Line continuation — skip both
          do_tokenize(cmd, i + 2, len, tokens, current, env_fn)
        else
          escaped = next || "\\"
          new_current = (current || "") <> escaped
          do_tokenize(cmd, i + 2, len, tokens, new_current, env_fn)
        end

      # Shell operators
      c in ["|", "&", ";", ">", "<"] ->
        tokens = if current, do: [current | tokens], else: tokens
        {op, new_i} = scan_operator(cmd, i, len)
        do_tokenize(cmd, new_i, len, [{:op, op} | tokens], nil, env_fn)

      # Whitespace — token separator
      c in [" ", "\t"] ->
        tokens = if current, do: [current | tokens], else: tokens
        do_tokenize(cmd, i + 1, len, tokens, nil, env_fn)

      # Dollar sign — variable expansion
      c == "$" ->
        {expanded, new_i} = scan_dollar(cmd, i, len, env_fn)
        new_current = (current || "") <> expanded
        do_tokenize(cmd, new_i, len, tokens, new_current, env_fn)

      # Regular character
      true ->
        new_current = (current || "") <> c
        do_tokenize(cmd, i + 1, len, tokens, new_current, env_fn)
    end
  end

  defp scan_single_quoted(cmd, i, len) do
    case :binary.match(cmd, "'", scope: {i, byte_size(cmd) - i}) do
      {pos, _} ->
        content = String.slice(cmd, i, pos - i)
        {content, pos + 1}

      :nomatch ->
        content = String.slice(cmd, i, len - i)
        {content, len}
    end
  end

  defp scan_double_quoted(cmd, i, len, env_fn) do
    do_scan_dq(cmd, i, len, "", env_fn)
  end

  defp do_scan_dq(cmd, i, len, acc, env_fn) when i >= len, do: {acc, len}

  defp do_scan_dq(cmd, i, len, acc, env_fn) do
    c = String.at(cmd, i)

    cond do
      c == "\"" ->
        {acc, i + 1}

      c == "\\" ->
        next = String.at(cmd, i + 1)

        if next in ["$", "`", "\"", "\\", "\n"] do
          char = if next == "\n", do: "", else: next
          do_scan_dq(cmd, i + 2, len, acc <> char, env_fn)
        else
          do_scan_dq(cmd, i + 2, len, acc <> "\\" <> (next || ""), env_fn)
        end

      c == "$" ->
        {expanded, new_i} = scan_dollar(cmd, i, len, env_fn)
        do_scan_dq(cmd, new_i, len, acc <> expanded, env_fn)

      true ->
        do_scan_dq(cmd, i + 1, len, acc <> c, env_fn)
    end
  end

  defp scan_dollar(cmd, i, len, env_fn) do
    next = String.at(cmd, i + 1)

    cond do
      next == "(" ->
        # $(...) command substitution — return as-is
        {span, new_i} = scan_balanced(cmd, i + 1, len, "(", ")")
        {"$" <> span, new_i}

      next == "{" ->
        # ${VAR} parameter expansion — return as-is or expand
        {span, new_i} = scan_balanced(cmd, i + 1, len, "{", "}")
        inner = String.slice(span, 1, String.length(span) - 2)

        expanded =
          if env_fn do
            env_fn.(inner) || "${#{inner}}"
          else
            "$" <> span
          end

        {expanded, new_i}

      next != nil and (next =~ ~r/[A-Za-z_]/ or next == "?") ->
        # $VAR simple expansion
        {var_name, new_i} = scan_var_name(cmd, i + 1, len)

        expanded =
          if env_fn do
            env_fn.(var_name) || "$#{var_name}"
          else
            "$#{var_name}"
          end

        {expanded, new_i}

      true ->
        {"$", i + 1}
    end
  end

  defp scan_balanced(cmd, i, len, open, close) do
    do_scan_balanced(cmd, i + 1, len, open, close, 1, String.at(cmd, i))
  end

  defp do_scan_balanced(_cmd, i, len, _open, _close, 0, acc), do: {acc, i}
  defp do_scan_balanced(_cmd, i, len, _open, _close, _depth, acc) when i >= len, do: {acc, len}

  defp do_scan_balanced(cmd, i, len, open, close, depth, acc) do
    c = String.at(cmd, i)

    if c == open do
      do_scan_balanced(cmd, i + 1, len, open, close, depth + 1, acc <> c)
    else
      if c == close do
        new_acc = acc <> c
        if depth - 1 == 0 do
          {new_acc, i + 1}
        else
          do_scan_balanced(cmd, i + 1, len, open, close, depth - 1, new_acc)
        end
      else
        do_scan_balanced(cmd, i + 1, len, open, close, depth, acc <> c)
      end
    end
  end

  defp scan_var_name(cmd, i, len) do
    do_scan_var_name(cmd, i, len, "")
  end

  defp do_scan_var_name(cmd, i, len, acc) when i >= len, do: {acc, len}

  defp do_scan_var_name(cmd, i, len, acc) do
    c = String.at(cmd, i)

    if c =~ ~r/[A-Za-z0-9_]/ do
      do_scan_var_name(cmd, i + 1, len, acc <> c)
    else
      {acc, i}
    end
  end

  defp scan_operator(cmd, i, len) do
    c = String.at(cmd, i)
    next = String.at(cmd, i + 1)

    case {c, next} do
      {"&", "&"} -> {"&&", i + 2}
      {"&", _} -> {"&", i + 1}
      {"|", "|"} -> {"||", i + 2}
      {"|", _} -> {"|", i + 1}
      {";", ";"} -> {";;", i + 2}
      {";", _} -> {";", i + 1}
      {">", ">"} -> {">>", i + 2}
      {">", "&"} -> {">&", i + 2}
      {">", _} -> {">", i + 1}
      {"<", "<"} -> {"<<", i + 2}
      {"<", _} -> {"<", i + 1}
      _ -> {c, i + 1}
    end
  end

  defp scan_to_end_of_line(cmd, i, len) do
    case :binary.match(cmd, "\n", scope: {i, byte_size(cmd) - i}) do
      {pos, _} ->
        {String.slice(cmd, i, pos - i), pos}

      :nomatch ->
        {String.slice(cmd, i, len - i), len}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: quoting
  # ---------------------------------------------------------------------------

  defp quote_args(args) do
    args
    |> Enum.map(&quote_one/1)
    |> Enum.join(" ")
  end

  defp quote_one(arg) do
    if arg == "" or Regex.match?(~r/[^a-zA-Z0-9@%_\-+=:,.\/:]/u, arg) do
      "'#{String.replace(arg, "'", "'\\''")}"
    else
      arg
    end
  end

  # ---------------------------------------------------------------------------
  # Private: malformed token detection
  # ---------------------------------------------------------------------------

  defp count_quote_parity(command) do
    do_count_parity(command, 0, false, false, 0, 0)
  end

  defp do_count_parity(cmd, i, in_single, in_double, dc, sc) do
    if i >= String.length(cmd) do
      %{double_count: dc, single_count: sc}
    else
      c = String.at(cmd, i)

      cond do
        c == "\\" and not in_single ->
          do_count_parity(cmd, i + 2, in_single, in_double, dc, sc)

        c == "\"" and not in_single ->
          do_count_parity(cmd, i + 1, in_single, not in_double, dc + 1, sc)

        c == "'" and not in_double ->
          do_count_parity(cmd, i + 1, not in_single, in_double, dc, sc + 1)

        true ->
          do_count_parity(cmd, i + 1, in_single, in_double, dc, sc)
      end
    end
  end

  defp unbalanced_braces?(text) do
    open = length(Regex.scan(~r/\{/, text))
    close = length(Regex.scan(~r/\}/, text))
    open != close
  end

  defp unbalanced_parens?(text) do
    open = length(Regex.scan(~r/\(/, text))
    close = length(Regex.scan(~r/\)/, text))
    open != close
  end

  defp unbalanced_brackets?(text) do
    open = length(Regex.scan(~r/\[/, text))
    close = length(Regex.scan(~r/\]/, text))
    open != close
  end

  defp odd_unescaped_quotes?(text) do
    dq = length(Regex.scan(~r/(?<!\\)"/, text))
    sq = length(Regex.scan(~r/(?<!\\)'/, text))
    rem(dq, 2) != 0 or rem(sq, 2) != 0
  end

  # ---------------------------------------------------------------------------
  # Private: single-quote bug detection
  # ---------------------------------------------------------------------------

  defp do_detect_sq_bug(cmd, i, in_sq, in_dq) do
    if i >= String.length(cmd) do
      false
    else
      c = String.at(cmd, i)

      cond do
        c == "\\" and not in_sq ->
          do_detect_sq_bug(cmd, i + 2, in_sq, in_dq)

        c == "\"" and not in_sq ->
          do_detect_sq_bug(cmd, i + 1, in_sq, not in_dq)

        c == "'" and not in_dq ->
          if in_sq do
            # Closing a single quote — count trailing backslashes
            {bs_count, _} = count_trailing_backslashes(cmd, i - 1)

            cond do
              bs_count > 0 and rem(bs_count, 2) == 1 ->
                # Odd trailing backslashes — definitely a bug
                true

              bs_count > 0 and rem(bs_count, 2) == 0 ->
                # Even trailing backslashes — bug only if a later ' exists
                later_sq = String.contains?(String.slice(cmd, i + 1, String.length(cmd)), "'")
                if later_sq, do: true, else: do_detect_sq_bug(cmd, i + 1, false, in_dq)

              true ->
                do_detect_sq_bug(cmd, i + 1, false, in_dq)
            end
          else
            do_detect_sq_bug(cmd, i + 1, true, in_dq)
          end

        true ->
          do_detect_sq_bug(cmd, i + 1, in_sq, in_dq)
      end
    end
  end

  defp count_trailing_backslashes(cmd, j) do
    do_count_bs(cmd, j, 0)
  end

  defp do_count_bs(_cmd, j, count) when j < 0, do: {count, j}

  defp do_count_bs(cmd, j, count) do
    if String.at(cmd, j) == "\\" do
      do_count_bs(cmd, j - 1, count + 1)
    else
      {count, j}
    end
  end
end
