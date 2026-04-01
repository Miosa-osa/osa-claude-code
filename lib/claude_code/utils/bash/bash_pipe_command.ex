defmodule ClaudeCode.Utils.Bash.BashPipeCommand do
  @moduledoc """
  Bash pipe command rearrangement utilities.

  Ported from `src/utils/bash/bashPipeCommand.ts`.

  Provides `rearrange_pipe_command/1` which rewrites a piped shell command so
  that `< /dev/null` is injected after the first segment, not at the end:

      before: eval 'cmd1 | cmd2' < /dev/null
      after:  eval 'cmd1 < /dev/null | cmd2'

  This is critical for pipe commands where eval would otherwise redirect the
  stdin of the LAST command in the pipeline rather than the first.

  ## Bail-out conditions

  Several patterns make accurate pipe-boundary detection impossible with the
  shell-quote parser. In those cases the function falls back to
  `quote_with_eval_stdin_redirect/1` which wraps the whole command in single
  quotes and appends `< /dev/null` at the shell level (redirecting eval's
  stdin). Bail-out conditions:

  * Backticks (`` ` ``) — shell-quote doesn't handle backtick substitution
  * `$(` command substitution — shell-quote tokenises `(` as an operator
  * `$VAR` / `${VAR}` variable references — shell-quote expands these to empty
    string when no env is supplied, silently dropping them
  * Bash control structures (`for`, `while`, `until`, `if`, `case`, `select`)
  * Bare newlines after joining continuation lines — shell-quote treats them as
    whitespace and would silently merge pipelines
  * `\\'` in single-quoted strings (single-quote-bug exploit)
  * Parse failure or malformed tokens from shell-quote
  * No `|` operator found (not a piped command)
  """

  alias ClaudeCode.Utils.Bash.ShellQuote

  # Regex: shell variable reference — $VAR, ${VAR}, $_
  @var_ref_re ~r/\$[A-Za-z_{]/

  # Regex: control structures followed by whitespace
  @control_structure_re ~r/\b(for|while|until|if|case|select)\s/

  # Regex: environment variable assignment — VAR=value at start of string
  @env_var_re ~r/^[A-Za-z_][A-Za-z0-9_]*=/

  # File descriptors allowed in redirections
  @allowed_fds ~w(0 1 2)

  # Command separator operators (reset env-var context)
  @cmd_separators ~w(&& || ;)

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Rearrange a piped command to place `< /dev/null` after the first segment.

  Returns a string suitable for passing to `eval` (or a shell's `-c` flag)
  that correctly redirects stdin of the first pipe segment to `/dev/null`.
  """
  @spec rearrange_pipe_command(String.t()) :: String.t()
  def rearrange_pipe_command(command) do
    cond do
      String.contains?(command, "`") ->
        quote_with_eval_stdin_redirect(command)

      String.contains?(command, "$(") ->
        quote_with_eval_stdin_redirect(command)

      Regex.match?(@var_ref_re, command) ->
        quote_with_eval_stdin_redirect(command)

      contains_control_structure?(command) ->
        quote_with_eval_stdin_redirect(command)

      true ->
        joined = join_continuation_lines(command)

        cond do
          String.contains?(joined, "\n") ->
            quote_with_eval_stdin_redirect(command)

          ShellQuote.has_shell_quote_single_quote_bug(joined) ->
            quote_with_eval_stdin_redirect(command)

          true ->
            case ShellQuote.try_parse_shell_command(joined) do
              {:error, _} ->
                quote_with_eval_stdin_redirect(command)

              {:ok, tokens} ->
                if ShellQuote.has_malformed_tokens(joined, tokens) do
                  quote_with_eval_stdin_redirect(command)
                else
                  first_pipe_index = find_first_pipe_operator(tokens)

                  if first_pipe_index <= 0 do
                    quote_with_eval_stdin_redirect(command)
                  else
                    # Rebuild: first_cmd < /dev/null | rest
                    before_parts = build_command_parts(tokens, 0, first_pipe_index)
                    after_parts = build_command_parts(tokens, first_pipe_index, length(tokens))

                    parts = before_parts ++ ["< /dev/null"] ++ after_parts
                    single_quote_for_eval(Enum.join(parts, " "))
                  end
                end
            end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: pipe operator search
  # ---------------------------------------------------------------------------

  defp find_first_pipe_operator(tokens) do
    tokens
    |> Enum.with_index()
    |> Enum.find_index(fn {token, _i} ->
      case token do
        {:op, "|"} -> true
        _ -> false
      end
    end)
    |> case do
      nil -> -1
      idx -> idx
    end
  end

  # ---------------------------------------------------------------------------
  # Private: command part building
  # ---------------------------------------------------------------------------

  defp build_command_parts(tokens, start_idx, end_idx) do
    tokens
    |> Enum.slice(start_idx, end_idx - start_idx)
    |> do_build_command_parts(false, [])
  end

  defp do_build_command_parts([], _seen_non_env_var, parts), do: Enum.reverse(parts)

  defp do_build_command_parts([token | rest], seen, parts) do
    case token do
      # String token — check for FD-prefix redirect lookahead
      text when is_binary(text) ->
        case check_fd_redirect(text, rest) do
          {:fd_redirect, combined, skip_count} ->
            rest_after_skip = Enum.drop(rest, skip_count)
            do_build_command_parts(rest_after_skip, seen, [combined | parts])

          :no_fd_redirect ->
            is_env_var = not seen and env_var_assignment?(text)

            part =
              if is_env_var do
                eq_idx = :binary.match(text, "=") |> elem(0)
                name = binary_part(text, 0, eq_idx)
                value = binary_part(text, eq_idx + 1, byte_size(text) - eq_idx - 1)
                "#{name}=#{ShellQuote.quote([value])}"
              else
                ShellQuote.quote([text])
              end

            do_build_command_parts(rest, not is_env_var or seen, [part | parts])
        end

      # Glob operator — preserve pattern unquoted
      {:op, "glob", pattern} ->
        do_build_command_parts(rest, seen, [pattern | parts])

      # Command separator operator — reset env-var context
      {:op, op} when op in @cmd_separators ->
        do_build_command_parts(rest, false, [op | parts])

      # Regular operator
      {:op, op} ->
        do_build_command_parts(rest, seen, [op | parts])

      _ ->
        do_build_command_parts(rest, seen, parts)
    end
  end

  # Check if the current token is a file descriptor digit and the next tokens
  # form a redirection like `2>&1` or `2>/dev/null` or `2> &1`.
  defp check_fd_redirect(text, rest) do
    if text in @allowed_fds and length(rest) >= 2 do
      op_token = Enum.at(rest, 0)
      target_token = Enum.at(rest, 1)

      case op_token do
        {:op, ">>"} ->
          :no_fd_redirect

        {:op, ">&"} ->
          if is_binary(target_token) and target_token in @allowed_fds do
            {:fd_redirect, "#{text}>&#{target_token}", 2}
          else
            :no_fd_redirect
          end

        {:op, ">"} ->
          cond do
            target_token == "/dev/null" ->
              {:fd_redirect, "#{text}>/dev/null", 2}

            is_binary(target_token) and String.starts_with?(target_token, "&") ->
              fd = String.slice(target_token, 1, String.length(target_token) - 1)

              if fd in @allowed_fds do
                {:fd_redirect, "#{text}>&#{fd}", 2}
              else
                :no_fd_redirect
              end

            true ->
              :no_fd_redirect
          end

        _ ->
          :no_fd_redirect
      end
    else
      :no_fd_redirect
    end
  end

  # ---------------------------------------------------------------------------
  # Private: quoting / fallback
  # ---------------------------------------------------------------------------

  # Wrap the command in single quotes for eval, append `< /dev/null` at shell level.
  defp quote_with_eval_stdin_redirect(command) do
    single_quote_for_eval(command) <> " < /dev/null"
  end

  # Single-quote a string for eval. Escapes embedded single quotes via '"'"'.
  # This avoids double-quote mode which would escape `!` → `\!`, corrupting
  # jq/awk filters like `select(.x != .y)`.
  defp single_quote_for_eval(s) do
    "'" <> String.replace(s, "'", ~S('"'"')) <> "'"
  end

  # ---------------------------------------------------------------------------
  # Private: helpers
  # ---------------------------------------------------------------------------

  defp contains_control_structure?(command) do
    Regex.match?(@control_structure_re, command)
  end

  defp env_var_assignment?(str) do
    Regex.match?(@env_var_re, str)
  end

  # Join backslash-continuation lines. Only joins when there is an odd number
  # of backslashes before the newline (the last one escapes the newline).
  defp join_continuation_lines(command) do
    Regex.replace(~r/\\+\n/, command, fn match ->
      bs_count = String.length(match) - 1

      if rem(bs_count, 2) == 1 do
        String.duplicate("\\", bs_count - 1)
      else
        match
      end
    end)
  end
end
