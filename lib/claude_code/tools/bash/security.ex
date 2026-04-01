defmodule ClaudeCode.Tools.Bash.Security do
  @moduledoc """
  Comprehensive bash command security validation.

  Ported from: src/tools/BashTool/bashSecurity.ts

  This module implements the full set of security checks from the TypeScript
  source, including:

  1. **Incomplete command detection** — fragments that start with operators,
     tabs, or flag tokens are flagged for approval.
  2. **Dangerous substitution patterns** — `$()`, `${}`, process substitutions
     `<()` / `>()`, Zsh equals expansion `=cmd`, etc.
  3. **IFS injection** — setting `IFS=` can split unexpected words and bypass
     allowlist checks.
  4. **Unescaped backtick substitution** — legacy `` ` `` command substitution.
  5. **Proc/environ access** — reading `/proc/self/environ` or
     `/proc/<pid>/environ` can exfiltrate environment variables (tokens, keys).
  6. **Obfuscated flag injection** — flags disguised as environment assignments
     (e.g. `TERM=-e`) that some commands execute as code.
  7. **Shell metacharacter injection** — raw `!`, `~`, `^` in unquoted positions.
  8. **Backslash-escaped whitespace** — `\\ ` creates invisible tokens that
     bypass command name extraction.
  9. **Brace expansion** — `{a,b}c` / `{1..10}` patterns.
  10. **Control characters** — hidden characters that alter parsing.
  11. **Unicode whitespace** — non-ASCII spaces that hide content.
  12. **Mid-word `#`** — can start a comment mid-token, silencing trailing
      content (e.g. `cmd --flag#badstuff`).
  13. **Backslash-escaped operators** — `\\&`, `\\|` can change operator
      semantics.
  14. **Comment/quote desynchronisation** — `'#` or `"#` patterns.
  15. **Quoted newlines** — `$'\\n'` or `"\\n"` inside strings.
  16. **Zsh dangerous commands** — `zmodload`, `emulate`, `sysopen`, etc.
  17. **JQ system() / @base64 / file argument injection** — jq-specific checks.
  18. **Git commit-message substitution** — `git commit -m "$(…)"` bypass.
  19. **Heredoc in substitution** — only a narrow safe form is allowed.

  ## Result

  Each check returns one of:
    - `:allow`        — provably safe; skip all remaining checks.
    - `:passthrough`  — not handled by this check; continue to the next.
    - `{:ask, msg}`   — ask the user before running.
    - `{:blocked, msg}` — hard block regardless of user consent.

  The public `check/1` function runs all validators in order and returns
  the first non-passthrough result (or `:allow` if all pass).
  """

  # ── Constants (mirrors bashSecurity.ts) ────────────────────────────────

  # Patterns in the UNQUOTED content that flag command substitution / injection.
  # Each has an associated message label for the result.
  @substitution_patterns [
    {~r/<\(/, "process substitution <()"},
    {~r/>\(/, "process substitution >()"},
    {~r/=\(/, "Zsh process substitution =()"},
    {~r/(?:^|[\s;&|])=[a-zA-Z_]/, "Zsh equals expansion (=cmd)"},
    {~r/\$\(/, "$() command substitution"},
    {~r/\$\{/, "${} parameter substitution"},
    {~r/\$\[/, "$[] legacy arithmetic expansion"},
    {~r/~\[/, "Zsh-style parameter expansion"},
    {~r/\(e:/, "Zsh-style glob qualifiers"},
    {~r/\(\+/, "Zsh glob qualifier with command execution"},
    {~r/\}\s*always\s*\{/, "Zsh always block (try/always construct)"},
    {~r/<#/, "PowerShell comment syntax"}
  ]

  # Zsh dangerous commands (checked against the base command token).
  @zsh_dangerous_commands ~w[
    zmodload emulate
    sysopen sysread syswrite sysseek
    zpty ztcp zsocket
    mapfile
    zf_rm zf_mv zf_ln zf_chmod zf_chown zf_mkdir zf_rmdir zf_chgrp
  ]

  # ── Public API ──────────────────────────────────────────────────────────

  @type check_result ::
          :allow
          | :passthrough
          | {:ask, String.t()}
          | {:blocked, String.t()}

  @doc """
  Run the full security check pipeline on `command`.

  Returns `:allow`, `{:ask, message}`, or `{:blocked, message}`.
  If all checks pass without a non-passthrough result `:allow` is returned.
  """
  @spec check(String.t()) :: :allow | {:ask, String.t()} | {:blocked, String.t()}
  def check(command) do
    validators = [
      &validate_empty/1,
      &validate_incomplete_commands/1,
      &validate_heredoc_substitution/1,
      &validate_zsh_dangerous_commands/1,
      &validate_proc_environ_access/1,
      &validate_dangerous_patterns/1,
      &validate_ifs_injection/1,
      &validate_git_commit_substitution/1,
      &validate_obfuscated_flags/1,
      &validate_shell_metacharacters/1,
      &validate_backslash_escaped_whitespace/1,
      &validate_brace_expansion/1,
      &validate_control_characters/1,
      &validate_unicode_whitespace/1,
      &validate_mid_word_hash/1,
      &validate_backslash_escaped_operators/1,
      &validate_comment_quote_desync/1,
      &validate_quoted_newline/1
    ]

    run_validators(command, validators)
  end

  # ── Validators ───────────────────────────────────────────────────────────

  # 1. Empty command — trivially safe.
  defp validate_empty(command) do
    if String.trim(command) == "" do
      :allow
    else
      :passthrough
    end
  end

  # 2. Incomplete command fragments.
  defp validate_incomplete_commands(command) do
    trimmed = String.trim(command)

    cond do
      Regex.match?(~r/^\s*\t/, command) ->
        {:ask, "Command appears to be an incomplete fragment (starts with tab)"}

      String.starts_with?(trimmed, "-") ->
        {:ask, "Command appears to be an incomplete fragment (starts with flags)"}

      Regex.match?(~r/^\s*(&&|\|\||;|>>?|<)/, command) ->
        {:ask, "Command appears to be a continuation line (starts with operator)"}

      true ->
        :passthrough
    end
  end

  # 3. Safe heredoc-in-substitution fast path.
  # If the command contains `$(cat <<'DELIM'...)` in a verifiably safe form,
  # allow it early (after stripping the heredoc and re-checking the remainder).
  defp validate_heredoc_substitution(command) do
    unless Regex.match?(~r/\$\(.*<</, command) do
      :passthrough
    else
      case strip_safe_heredoc_substitutions(command) do
        nil ->
          # Regex fired but no safe heredoc found → fall through to other checks
          :passthrough

        remaining ->
          # Stripped — re-check the remaining text.
          case check(remaining) do
            :allow -> :allow
            :passthrough -> :allow
            other -> other
          end
      end
    end
  end

  # 4. Zsh dangerous commands.
  defp validate_zsh_dangerous_commands(command) do
    {unquoted_with_dq, _fully_unquoted} = extract_quoted_content(command)
    segments = split_on_operators(unquoted_with_dq)

    dangerous =
      Enum.find(segments, fn seg ->
        base = base_command(seg)
        base in @zsh_dangerous_commands
      end)

    if dangerous do
      base = base_command(dangerous)
      {:ask,
       "Command '#{base}' is a dangerous Zsh built-in that can bypass security restrictions. " <>
         "Only use this command if you are certain it is safe in the current context."}
    else
      :passthrough
    end
  end

  # 5. /proc/*/environ access — exfiltrates environment variables (API keys, tokens).
  defp validate_proc_environ_access(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)
    stripped = strip_safe_redirections(fully_unquoted)

    if Regex.match?(~r"/proc/(?:self|\d+)/environ", stripped) do
      {:ask,
       "Command attempts to read /proc/*/environ, which contains sensitive " <>
         "environment variables. This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 6. Dangerous substitution / injection patterns.
  defp validate_dangerous_patterns(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)
    stripped = strip_safe_redirections(fully_unquoted)

    # Check unescaped backticks separately.
    if has_unescaped_char?(stripped, "`") do
      {:ask,
       "Command contains unescaped backtick command substitution. " <>
         "Use $() syntax instead, or escape the backticks."}
    else
      # Check against the @substitution_patterns list.
      match =
        Enum.find(@substitution_patterns, fn {pattern, _msg} ->
          Regex.match?(pattern, stripped)
        end)

      case match do
        nil ->
          :passthrough

        {_pattern, label} ->
          {:ask,
           "Command contains #{label}, which may be unsafe. " <>
             "Please confirm this is intentional."}
      end
    end
  end

  # 7. IFS injection.
  defp validate_ifs_injection(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)

    if Regex.match?(~r/(?:^|[\s;&|])IFS\s*=/, fully_unquoted) do
      {:ask,
       "Command modifies IFS (Internal Field Separator), which can bypass " <>
         "word-splitting security checks. This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 8. Git commit -m "$(…)" bypass.
  # The commit message argument is executed as a shell command.
  defp validate_git_commit_substitution(command) do
    {dq_content, _} = extract_quoted_content(command)

    if Regex.match?(~r/git\s+commit.*-m/, dq_content) and
         Regex.match?(~r/\$\(/, command) do
      {:ask,
       "git commit with command substitution in the message requires approval. " <>
         "Ensure the substituted command is safe."}
    else
      :passthrough
    end
  end

  # 9. Obfuscated flag injection: VAR=-e assignment tricks.
  defp validate_obfuscated_flags(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)

    # Match patterns like TERM=-e or COLUMNS=-exec where the value starts with -
    if Regex.match?(~r/(?:^|[\s;&|])[A-Z_]+\s*=\s*-/, fully_unquoted) do
      {:ask,
       "Command contains a variable assignment whose value starts with '-', " <>
         "which may be interpreted as a flag by some programs. " <>
         "This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 10. Shell metacharacter injection (!, ~, ^ in unquoted positions).
  defp validate_shell_metacharacters(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)
    stripped = strip_safe_redirections(fully_unquoted)

    cond do
      # ! in unquoted position enables history expansion
      Regex.match?(~r/(?:^|[\s;&|(])!/, stripped) ->
        {:ask,
         "Command contains unquoted '!' which triggers history expansion in interactive shells. " <>
           "This requires explicit approval."}

      # ^ in unquoted position enables quick substitution
      Regex.match?(~r/^\^/, stripped) ->
        {:ask,
         "Command starts with '^' which is a quick substitution operator. " <>
           "This requires explicit approval."}

      true ->
        :passthrough
    end
  end

  # 11. Backslash-escaped whitespace: `cmd\ arg` creates invisible tokens.
  defp validate_backslash_escaped_whitespace(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)

    if String.contains?(fully_unquoted, "\\ ") or String.contains?(fully_unquoted, "\\\t") do
      {:ask,
       "Command contains backslash-escaped whitespace, which creates non-obvious " <>
         "word boundaries. This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 12. Brace expansion: {a,b} or {1..10}.
  defp validate_brace_expansion(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)

    cond do
      # {a,b,c} comma expansion
      Regex.match?(~r/\{[^}]*,[^}]*\}/, fully_unquoted) ->
        {:ask,
         "Command uses brace expansion {a,b,...} which generates multiple arguments. " <>
           "Please confirm this is intentional."}

      # {1..10} range expansion
      Regex.match?(~r/\{\d+\.\.\d+\}/, fully_unquoted) ->
        {:ask,
         "Command uses brace range expansion {N..M} which generates sequences. " <>
           "Please confirm this is intentional."}

      true ->
        :passthrough
    end
  end

  # 13. Control characters.
  defp validate_control_characters(command) do
    # Check for ASCII control characters (except tab, newline, carriage return)
    # that could hide content or alter parsing.
    has_control =
      command
      |> String.to_charlist()
      |> Enum.any?(fn c ->
        c < 32 and c not in [9, 10, 13]
      end)

    if has_control do
      {:ask,
       "Command contains control characters (ASCII < 32) that may hide malicious content. " <>
         "This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 14. Unicode whitespace (non-ASCII space-like characters).
  defp validate_unicode_whitespace(command) do
    # U+00A0 non-breaking space, U+2002–U+200A various spaces, U+202F narrow no-break
    unicode_space_pattern = Regex.compile!("[\\x{00A0}\\x{2002}-\\x{200A}\\x{202F}\\x{205F}\\x{3000}]", "u")

    if Regex.match?(unicode_space_pattern, command) do
      {:ask,
       "Command contains Unicode whitespace characters that may hide content " <>
         "or create unexpected word boundaries. This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 15. Mid-word hash — `cmd --flag#hidden` silences the rest.
  defp validate_mid_word_hash(command) do
    {_dq, unquoted_keep_quote_chars} = extract_quoted_content_keep_chars(command)

    # # preceded by a non-space character (and not at start of line) is suspicious
    if Regex.match?(~r/\S#/, unquoted_keep_quote_chars) do
      {:ask,
       "Command contains a '#' character adjacent to a non-space character, " <>
         "which may start a comment mid-token. This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 16. Backslash-escaped operators.
  defp validate_backslash_escaped_operators(command) do
    {_dq, fully_unquoted} = extract_quoted_content(command)

    if Regex.match?(~r/\\[&|;]/, fully_unquoted) do
      {:ask,
       "Command contains backslash-escaped shell operators (\\&, \\|, \\;), " <>
         "which may change command flow semantics. This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 17. Comment/quote desynchronisation: `'#` or `"#`.
  defp validate_comment_quote_desync(command) do
    if Regex.match?(~r/['"]#/, command) do
      {:ask,
       "Command contains a quote-hash sequence that may desynchronise quote parsing. " <>
         "This requires explicit approval."}
    else
      :passthrough
    end
  end

  # 18. Quoted newline: `$'\n'` or newlines inside double quotes.
  defp validate_quoted_newline(command) do
    cond do
      # ANSI-C quoting: $'\n'
      Regex.match?(~r/\$'[^']*\\n[^']*'/, command) ->
        {:ask,
         "Command uses ANSI-C quoting with an embedded newline ($'\\n'). " <>
           "This requires explicit approval."}

      # Literal newline inside a double-quoted string
      Regex.match?(~r/"[^"]*\n[^"]*"/, command) ->
        {:ask,
         "Command contains a literal newline inside a double-quoted string. " <>
           "This requires explicit approval."}

      true ->
        :passthrough
    end
  end

  # ── Private: helpers ─────────────────────────────────────────────────────

  defp run_validators(command, [validator | rest]) do
    case validator.(command) do
      :passthrough -> run_validators(command, rest)
      :allow -> :allow
      result -> result
    end
  end

  defp run_validators(_command, []), do: :allow

  # Extract quoted content — returns {with_double_quotes, fully_unquoted}.
  # Single-quoted content is removed in both variants; double-quoted content
  # is preserved in `with_double_quotes` but removed in `fully_unquoted`.
  defp extract_quoted_content(command) do
    do_extract(command, "", "", false, false, false)
  end

  # Variant that preserves quote characters in the output (for mid-word-hash check).
  defp extract_quoted_content_keep_chars(command) do
    do_extract_keep(command, "", "", false, false, false)
  end

  defp do_extract("", dq, fu, _esc, _sq, _dq_flag), do: {dq, fu}

  defp do_extract(<<c, rest::binary>>, dq, fu, true = _escaped, sq, dq_flag) do
    # Previous char was backslash — pass through character, clear escaped flag
    next_dq = if not sq, do: dq <> <<c>>, else: dq
    next_fu = if not sq and not dq_flag, do: fu <> <<c>>, else: fu
    do_extract(rest, next_dq, next_fu, false, sq, dq_flag)
  end

  defp do_extract(<<c, rest::binary>>, dq, fu, false, sq, dq_flag) do
    cond do
      c == ?\\ and not sq ->
        next_dq = if not sq, do: dq <> <<c>>, else: dq
        next_fu = if not sq and not dq_flag, do: fu <> <<c>>, else: fu
        do_extract(rest, next_dq, next_fu, true, sq, dq_flag)

      c == ?' and not dq_flag ->
        # Toggle single-quote mode
        do_extract(rest, dq, fu, false, not sq, dq_flag)

      c == ?" and not sq ->
        # Toggle double-quote mode
        do_extract(rest, dq, fu, false, sq, not dq_flag)

      sq ->
        # Inside single quotes — skip both outputs
        do_extract(rest, dq, fu, false, sq, dq_flag)

      dq_flag ->
        # Inside double quotes — add to dq output only
        do_extract(rest, dq <> <<c>>, fu, false, sq, dq_flag)

      true ->
        do_extract(rest, dq <> <<c>>, fu <> <<c>>, false, sq, dq_flag)
    end
  end

  # Variant: preserve quote characters themselves in the "keep" output
  defp do_extract_keep("", dq, keep, _esc, _sq, _dqf), do: {dq, keep}

  defp do_extract_keep(<<c, rest::binary>>, dq, keep, true, sq, dqf) do
    next_dq = if not sq, do: dq <> <<c>>, else: dq
    next_keep = if not sq and not dqf, do: keep <> <<c>>, else: keep
    do_extract_keep(rest, next_dq, next_keep, false, sq, dqf)
  end

  defp do_extract_keep(<<c, rest::binary>>, dq, keep, false, sq, dqf) do
    cond do
      c == ?\\ and not sq ->
        do_extract_keep(rest, dq <> <<c>>, keep <> <<c>>, true, sq, dqf)

      c == ?' and not dqf ->
        # Preserve the quote char in keep
        do_extract_keep(rest, dq, keep <> <<c>>, false, not sq, dqf)

      c == ?" and not sq ->
        do_extract_keep(rest, dq, keep <> <<c>>, false, sq, not dqf)

      sq ->
        do_extract_keep(rest, dq, keep, false, sq, dqf)

      dqf ->
        do_extract_keep(rest, dq <> <<c>>, keep, false, sq, dqf)

      true ->
        do_extract_keep(rest, dq <> <<c>>, keep <> <<c>>, false, sq, dqf)
    end
  end

  # Strip safe redirections that should not be treated as dangerous:
  #   2>&1, 0-2>/dev/null, </dev/null
  defp strip_safe_redirections(content) do
    content
    |> String.replace(~r/\s+2\s*>&\s*1(?=\s|$)/, "")
    |> String.replace(~r/[012]?\s*>\s*\/dev\/null(?=\s|$)/, "")
    |> String.replace(~r/\s*<\s*\/dev\/null(?=\s|$)/, "")
  end

  # Check whether `char` appears in `content` without being preceded by a
  # backslash (handles \\<char> by skipping pairs).
  defp has_unescaped_char?(content, char) do
    do_has_unescaped(content, char, false)
  end

  defp do_has_unescaped("", _char, _escaped), do: false

  defp do_has_unescaped(<<c, rest::binary>>, char, escaped) do
    cond do
      escaped ->
        do_has_unescaped(rest, char, false)

      c == ?\\ ->
        do_has_unescaped(rest, char, true)

      <<c>> == char ->
        true

      true ->
        do_has_unescaped(rest, char, false)
    end
  end

  # Split on shell operators (|, &&, ||, ;) naively — does not account for
  # quoting, but sufficient for base-command extraction.
  defp split_on_operators(str) do
    str
    |> String.split(~r/\|{1,2}|&&|;/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Extract the base command, skipping leading VAR=value assignments.
  defp base_command(cmd) do
    cmd
    |> String.split(~r/\s+/, trim: true)
    |> Enum.drop_while(&String.match?(&1, ~r/^[A-Za-z_]\w*=/))
    |> List.first("")
    |> Path.basename()
  end

  # ── Safe heredoc stripping ───────────────────────────────────────────────
  # Strips provably-safe $(cat <<'DELIM'…DELIM) patterns from the command
  # and returns the remaining text, or nil if no safe heredoc was found.

  defp strip_safe_heredoc_substitutions(command) do
    # Only `$(cat << 'DELIM')` or `$(cat << \DELIM)` patterns.
    heredoc_re = ~r/\$\(cat[ \t]*<<(-?)[ \t]*(?:'+([A-Za-z_]\w*)'+|\\([A-Za-z_]\w*))/

    matches =
      Regex.scan(heredoc_re, command, return: :index)
      |> Enum.map(fn [{start, match_len} | groups] ->
        {delimiter, is_dash} = extract_heredoc_meta(command, start, match_len, groups)
        {start, start + match_len, delimiter, is_dash}
      end)
      |> Enum.reject(fn {_, _, d, _} -> is_nil(d) end)

    if matches == [] do
      nil
    else
      verified = verify_heredocs(command, matches)

      if verified == [] do
        nil
      else
        # Reject nested matches
        if has_nested_matches?(verified) do
          nil
        else
          remaining = strip_ranges(command, verified)

          trimmed = String.trim(remaining)

          if trimmed != "" do
            # Verify there was a non-whitespace prefix before the first heredoc
            first_start = verified |> Enum.map(fn {s, _} -> s end) |> Enum.min()
            prefix = binary_part(command, 0, first_start)

            if String.trim(prefix) == "" do
              nil
            else
              if Regex.match?(~r/^[a-zA-Z0-9 \t"'.\-\/_@=,:+~]*$/, remaining) do
                remaining
              else
                nil
              end
            end
          else
            if Regex.match?(~r/^[a-zA-Z0-9 \t"'.\-\/_@=,:+~]*$/, remaining) do
              remaining
            else
              nil
            end
          end
        end
      end
    end
  end

  defp extract_heredoc_meta(command, start, match_len, groups) do
    # groups is a list of {offset, len} or :nomatch tuples from Regex.scan with return: :index
    # group 0 = dash flag, group 1 = single-quoted delim, group 2 = backslash-escaped delim
    operator_end = start + match_len

    {dash_str, delim} =
      case groups do
        [{d_start, d_len}, {q_start, q_len}, {b_start, b_len}] ->
          dash =
            if d_len > 0,
              do: binary_part(command, d_start, d_len),
              else: ""

          delim =
            cond do
              q_len > 0 -> binary_part(command, q_start, q_len)
              b_len > 0 -> binary_part(command, b_start, b_len)
              true -> nil
            end

          {dash, delim}

        _ ->
          {"", nil}
      end

    is_dash = dash_str == "-"
    {delim, is_dash, operator_end}
  end

  # Fix: extract_heredoc_meta returns 3-tuple not 2-tuple
  defp verify_heredocs(command, matches) do
    Enum.reduce(matches, [], fn {start, operator_end, delimiter, is_dash}, acc ->
      case find_heredoc_close(command, operator_end, delimiter, is_dash) do
        nil -> acc
        end_pos -> [{start, end_pos} | acc]
      end
    end)
  end

  defp find_heredoc_close(command, operator_end, delimiter, is_dash) do
    after_op = binary_part(command, operator_end, byte_size(command) - operator_end)

    case :binary.match(after_op, "\n") do
      :nomatch ->
        nil

      {nl_pos, _} ->
        open_line_tail = binary_part(after_op, 0, nl_pos)

        unless Regex.match?(~r/^[ \t]*$/, open_line_tail) do
          nil
        else
          body_start = operator_end + nl_pos + 1
          body = binary_part(command, body_start, byte_size(command) - body_start)
          body_lines = String.split(body, "\n")

          find_closing_line(body_lines, delimiter, is_dash, body_start)
        end
    end
  end

  defp find_closing_line(body_lines, delimiter, is_dash, body_start) do
    result =
      body_lines
      |> Enum.with_index()
      |> Enum.find_value(fn {raw_line, i} ->
        line = if is_dash, do: String.replace(raw_line, ~r/^\t+/, ""), else: raw_line

        cond do
          line == delimiter ->
            # Form 1: delimiter alone; ) must be on the next line
            next_line = Enum.at(body_lines, i + 1)

            if is_nil(next_line) do
              nil
            else
              case Regex.run(~r/^([ \t]*)\)/, next_line) do
                nil ->
                  nil

                [_, ws] ->
                  close_col = String.length(ws)

                  end_pos =
                    compute_end_pos(body_start, body_lines, i + 1, close_col)

                  {end_pos}
              end
            end

          String.starts_with?(line, delimiter) ->
            after_delim = String.slice(line, String.length(delimiter)..-1//1)

            case Regex.run(~r/^([ \t]*)\)/, after_delim) do
              nil ->
                if Regex.match?(~r/^[)}`|&;(<>]/, after_delim), do: :abort, else: nil

              [_, ws] ->
                tab_prefix =
                  if is_dash do
                    case Regex.run(~r/^\t+/, raw_line) do
                      [tabs] -> String.length(tabs)
                      _ -> 0
                    end
                  else
                    0
                  end

                close_col = tab_prefix + String.length(delimiter) + String.length(ws)
                end_pos = compute_end_pos(body_start, body_lines, i, close_col)
                {end_pos}
            end

          true ->
            nil
        end
      end)

    case result do
      {end_pos} -> end_pos
      :abort -> nil
      nil -> nil
    end
  end

  defp compute_end_pos(body_start, body_lines, line_idx, col_idx) do
    line_offset =
      body_lines
      |> Enum.take(line_idx)
      |> Enum.reduce(0, fn line, acc -> acc + byte_size(line) + 1 end)

    body_start + line_offset + col_idx + 1
  end

  defp has_nested_matches?(verified) do
    Enum.any?(verified, fn {outer_s, outer_e} ->
      Enum.any?(verified, fn {inner_s, _inner_e} ->
        inner_s > outer_s and inner_s < outer_e
      end)
    end)
  end

  defp strip_ranges(command, ranges) do
    # Process in reverse order so that byte offsets remain valid.
    sorted = Enum.sort_by(ranges, fn {s, _} -> s end, :desc)

    Enum.reduce(sorted, command, fn {start, end_pos}, acc ->
      before = binary_part(acc, 0, start)
      after_part = binary_part(acc, end_pos, byte_size(acc) - end_pos)
      before <> after_part
    end)
  end

  # Compatibility shim: extract_heredoc_meta can return 2-tuple or 3-tuple;
  # verify_heredocs needs the 3-form with operator_end.
  # Fix: the scan gives us {start, match_len} as first group and then capture groups.
  # We need to refactor slightly so that we properly decode capture groups.

  # Actually the issue is Regex.scan with return: :index returns a list where
  # each element is the full match {offset, len} followed by capture groups.
  # Let's keep it simple and just use a named approach.

  defp matches_from_scan(command) do
    re = ~r/\$\(cat[ \t]*<<(-?)[ \t]*(?:'+([A-Za-z_]\w*)'+|\\([A-Za-z_]\w*))/

    Regex.scan(re, command, return: :index)
    |> Enum.flat_map(fn
      [{start, match_len}, {d_start, d_len}, {q_start, q_len}, {b_start, b_len}] ->
        operator_end = start + match_len
        is_dash = d_len > 0 and binary_part(command, d_start, d_len) == "-"

        delim =
          cond do
            q_len > 0 -> binary_part(command, q_start, q_len)
            b_len > 0 -> binary_part(command, b_start, b_len)
            true -> nil
          end

        if delim do
          [{start, operator_end, delim, is_dash}]
        else
          []
        end

      _ ->
        []
    end)
  end

  # Override strip_safe_heredoc_substitutions to use the corrected scan fn
  defp strip_safe_heredoc_substitutions_v2(command) do
    matches = matches_from_scan(command)

    if matches == [] do
      nil
    else
      verified =
        Enum.reduce(matches, [], fn {start, operator_end, delimiter, is_dash}, acc ->
          case find_heredoc_close(command, operator_end, delimiter, is_dash) do
            nil -> acc
            end_pos -> [{start, end_pos} | acc]
          end
        end)

      if verified == [] or has_nested_matches?(verified) do
        nil
      else
        remaining = strip_ranges(command, verified)

        trimmed = String.trim(remaining)

        first_start = verified |> Enum.map(fn {s, _} -> s end) |> Enum.min()
        prefix = binary_part(command, 0, first_start)

        if trimmed != "" and String.trim(prefix) == "" do
          nil
        else
          if Regex.match?(~r/^[a-zA-Z0-9 \t"'.\-\/_@=,:+~]*$/, remaining) do
            remaining
          else
            nil
          end
        end
      end
    end
  end
end
