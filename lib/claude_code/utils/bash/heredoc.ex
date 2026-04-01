defmodule ClaudeCode.Utils.Bash.Heredoc do
  @moduledoc """
  Heredoc extraction and restoration utilities.

  Ported from `src/utils/bash/heredoc.ts`.

  The shell-quote library (and equivalent Elixir parsers) parse `<<` as two
  separate `<` redirect operators, which breaks command splitting for heredoc
  syntax.  This module provides utilities to extract heredocs before parsing
  and restore them after.

  ## Supported heredoc variations

  * `<<WORD`      — basic heredoc
  * `<<'WORD'`    — single-quoted delimiter (no variable expansion)
  * `<<"WORD"`    — double-quoted delimiter (with variable expansion)
  * `<<-WORD`     — dash prefix (strips leading tabs)
  * `<<-'WORD'`   — combined dash and quoted

  ## Security

  When extraction fails, the command passes through unchanged.  This is safe
  because the unextracted heredoc will either cause parsing to fail (falling
  back to treating the whole command as one unit) or require manual approval.

  See the original TypeScript source for detailed inline security commentary.
  """

  @heredoc_placeholder_prefix "__HEREDOC_"
  @heredoc_placeholder_suffix "__"

  @type heredoc_info :: %{
          full_text: String.t(),
          delimiter: String.t(),
          operator_start_index: non_neg_integer(),
          operator_end_index: non_neg_integer(),
          content_start_index: non_neg_integer(),
          content_end_index: non_neg_integer()
        }

  @type extraction_result :: %{
          processed_command: String.t(),
          heredocs: %{String.t() => heredoc_info()}
        }

  # Regex for matching heredoc start syntax.
  # Group 1: optional dash for <<-
  # Group 2: optional quote char (' or ")
  # Group 3: quoted delimiter content
  # Group 4: unquoted delimiter
  @heredoc_start_regex ~r/(?<!<)<<(?!<)(-)?[ \t]*(?:(['"])(\\?\w+)\2|\\?(\w+))/

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Check if `command` contains heredoc syntax (quick check, does not validate).
  """
  @spec contains_heredoc(String.t()) :: boolean()
  def contains_heredoc(command) do
    String.contains?(command, "<<") and Regex.match?(@heredoc_start_regex, command)
  end

  @doc """
  Extract heredocs from `command` and replace them with placeholders.

  Returns an `extraction_result` map with:
  * `processed_command` — command with heredocs replaced by placeholders
  * `heredocs` — map from placeholder string to `heredoc_info`

  ## Options

  * `:quoted_only` — when `true`, only extract quoted heredocs (`<<'EOF'`,
    `<<"EOF"`, `<<\\EOF`).  Unquoted heredocs are tracked for nesting checks
    but not extracted.
  """
  @spec extract_heredocs(String.t(), keyword()) :: extraction_result()
  def extract_heredocs(command, opts \\ []) do
    empty = %{processed_command: command, heredocs: %{}}

    unless String.contains?(command, "<<") do
      empty
    else
      do_extract_heredocs(command, opts, empty)
    end
  end

  @doc """
  Restore heredoc placeholders in a list of strings.
  """
  @spec restore_heredocs([String.t()], %{String.t() => heredoc_info()}) :: [String.t()]
  def restore_heredocs(parts, heredocs) when map_size(heredocs) == 0, do: parts

  def restore_heredocs(parts, heredocs) do
    Enum.map(parts, &restore_heredocs_in_string(&1, heredocs))
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp generate_placeholder_salt do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end

  defp do_extract_heredocs(command, opts, empty) do
    # Security: bail out on $'...' or $"..." (ANSI-C / locale quoting — our
    # quote tracker doesn't handle the $ prefix)
    if Regex.match?(~r/\$['"]/, command) do
      empty
    else
      first_heredoc_pos = find_first_heredoc_pos(command)

      # Security: bail if backtick before first <<
      if first_heredoc_pos > 0 and
           String.contains?(String.slice(command, 0, first_heredoc_pos), "`") do
        empty
      else
        # Security: bail if unbalanced (( before first <<
        if first_heredoc_pos > 0 do
          before_heredoc = String.slice(command, 0, first_heredoc_pos)
          open_arith = length(Regex.scan(~r/\(\(/, before_heredoc))
          close_arith = length(Regex.scan(~r/\)\)/, before_heredoc))

          if open_arith > close_arith do
            empty
          else
            scan_and_apply(command, opts, empty)
          end
        else
          scan_and_apply(command, opts, empty)
        end
      end
    end
  end

  defp scan_and_apply(command, opts, empty) do
    quoted_only = opts[:quoted_only] || false
    {heredoc_matches, _skipped_ranges} = find_heredoc_matches(command, quoted_only)

    if heredoc_matches == [] do
      empty
    else
      apply_extractions(command, heredoc_matches)
    end
  end

  defp find_first_heredoc_pos(command) do
    case :binary.match(command, "<<") do
      {pos, _} -> pos
      :nomatch -> -1
    end
  end

  defp find_heredoc_matches(command, quoted_only) do
    state = %{
      in_single: false,
      in_double: false,
      in_comment: false,
      dq_escape_next: false,
      pending_backslashes: 0,
      scan_pos: 0
    }

    do_find_heredoc_matches(command, state, quoted_only, [], [])
  end

  defp do_find_heredoc_matches(command, state, quoted_only, acc_matches, acc_skipped) do
    case Regex.run(@heredoc_start_regex, command, return: :index, offset: state.scan_pos) do
      nil ->
        {Enum.reverse(acc_matches), acc_skipped}

      [{start_idx, match_len} | capture_indices] ->
        # Advance scanner to start_idx to check quoting context
        adv_state = advance_scan(command, state, start_idx)

        if adv_state.in_single or adv_state.in_double or adv_state.in_comment or
             rem(adv_state.pending_backslashes, 2) == 1 do
          new_state = %{adv_state | scan_pos: start_idx + 1}
          do_find_heredoc_matches(command, new_state, quoted_only, acc_matches, acc_skipped)
        else
          # Check if inside a skipped heredoc body
          inside_skipped =
            Enum.any?(acc_skipped, fn {cs, ce} ->
              start_idx > cs and start_idx < ce
            end)

          if inside_skipped do
            new_state = %{adv_state | scan_pos: start_idx + 1}
            do_find_heredoc_matches(command, new_state, quoted_only, acc_matches, acc_skipped)
          else
            full_match = String.slice(command, start_idx, match_len)

            process_heredoc_match(
              command,
              adv_state,
              full_match,
              capture_indices,
              start_idx,
              match_len,
              quoted_only,
              acc_matches,
              acc_skipped
            )
          end
        end
    end
  end

  defp process_heredoc_match(
         command,
         state,
         full_match,
         capture_indices,
         start_idx,
         match_len,
         quoted_only,
         acc_matches,
         acc_skipped
       ) do
    # Parse capture groups from the regex match
    # Group 1: dash (-) for <<-
    # Group 2: quote char
    # Group 3: quoted delimiter
    # Group 4: unquoted delimiter
    captures = parse_captures(command, capture_indices)
    quote_char = captures[2]
    delimiter = captures[3] || captures[4]
    is_dash = captures[1] == "-"

    if is_nil(delimiter) or delimiter == "" do
      new_state = %{state | scan_pos: start_idx + 1}
      do_find_heredoc_matches(command, new_state, quoted_only, acc_matches, acc_skipped)
    else
      operator_end_index = start_idx + match_len

      # Verify closing quote matches
      if quote_char != nil and String.at(command, operator_end_index - 1) != quote_char do
        new_state = %{state | scan_pos: start_idx + 1}
        do_find_heredoc_matches(command, new_state, quoted_only, acc_matches, acc_skipped)
      else
        is_escaped_delimiter = String.contains?(full_match, "\\")
        is_quoted_or_escaped = quote_char != nil or is_escaped_delimiter

        # Find first unquoted newline after operator_end_index
        case find_first_unquoted_newline(command, operator_end_index) do
          -1 ->
            new_state = %{state | scan_pos: start_idx + 1}
            do_find_heredoc_matches(command, new_state, quoted_only, acc_matches, acc_skipped)

          first_newline_offset ->
            same_line_content =
              String.slice(command, operator_end_index, first_newline_offset)

            # Security: check for trailing backslash-continuation
            trailing_bs = count_trailing_backslashes(same_line_content)

            if rem(trailing_bs, 2) == 1 do
              new_state = %{state | scan_pos: start_idx + 1}
              do_find_heredoc_matches(command, new_state, quoted_only, acc_matches, acc_skipped)
            else
              content_start_index = operator_end_index + first_newline_offset
              remaining = String.slice(command, content_start_index + 1, String.length(command))
              content_lines = String.split(remaining, "\n")

              {closing_line_index, overlaps_eof_token} =
                find_closing_delimiter(content_lines, delimiter, is_dash)

              if not is_quoted_or_escaped do
                # Unquoted heredoc: track body range for nesting checks but don't extract
                skip_end =
                  if closing_line_index == -1 do
                    String.length(command)
                  else
                    lines_up = Enum.take(content_lines, closing_line_index + 1)
                    content_start_index + 1 + (lines_up |> Enum.join("\n") |> String.length())
                  end

                new_skipped = acc_skipped ++ [{content_start_index, skip_end}]
                new_state = %{state | scan_pos: start_idx + 1}

                do_find_heredoc_matches(
                  command,
                  new_state,
                  quoted_only,
                  acc_matches,
                  new_skipped
                )
              else
                if closing_line_index == -1 or overlaps_eof_token do
                  new_state = %{state | scan_pos: start_idx + 1}

                  do_find_heredoc_matches(
                    command,
                    new_state,
                    quoted_only,
                    acc_matches,
                    acc_skipped
                  )
                else
                  lines_up = Enum.take(content_lines, closing_line_index + 1)
                  content_length = lines_up |> Enum.join("\n") |> String.length()
                  content_end_index = content_start_index + 1 + content_length

                  info = %{
                    full_text:
                      String.slice(command, start_idx, operator_end_index - start_idx) <>
                        "\n" <>
                        String.slice(
                          command,
                          content_start_index + 1,
                          content_end_index - (content_start_index + 1)
                        ),
                    delimiter: delimiter,
                    operator_start_index: start_idx,
                    operator_end_index: operator_end_index,
                    content_start_index: content_start_index,
                    content_end_index: content_end_index
                  }

                  new_state = %{state | scan_pos: start_idx + 1}

                  do_find_heredoc_matches(
                    command,
                    new_state,
                    quoted_only,
                    [info | acc_matches],
                    acc_skipped
                  )
                end
              end
            end
        end
      end
    end
  end

  defp parse_captures(command, indices) do
    indices
    |> Enum.with_index(1)
    |> Enum.reduce(%{}, fn {{start, len}, i}, acc ->
      val = if start >= 0 and len > 0, do: String.slice(command, start, len), else: nil
      Map.put(acc, i, val)
    end)
  end

  # Returns the character offset (from `from`) of the first unquoted newline,
  # or -1 if not found.
  defp find_first_unquoted_newline(command, from) do
    suffix = String.slice(command, from, String.length(command) - from)
    find_unquoted_newline_in(suffix, 0, false, false)
  end

  defp find_unquoted_newline_in(str, i, in_sq, in_dq) do
    if i >= String.length(str) do
      -1
    else
      c = String.at(str, i)

      cond do
        in_sq ->
          find_unquoted_newline_in(str, i + 1, c != "'", in_dq)

        in_dq ->
          if c == "\\" do
            find_unquoted_newline_in(str, i + 2, in_sq, in_dq)
          else
            find_unquoted_newline_in(str, i + 1, in_sq, c != "\"")
          end

        c == "\n" ->
          i

        c == "'" ->
          find_unquoted_newline_in(str, i + 1, true, in_dq)

        c == "\"" ->
          find_unquoted_newline_in(str, i + 1, in_sq, true)

        true ->
          find_unquoted_newline_in(str, i + 1, in_sq, in_dq)
      end
    end
  end

  defp count_trailing_backslashes(str) do
    str
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.take_while(&(&1 == "\\"))
    |> length()
  end

  defp find_closing_delimiter(content_lines, delimiter, strip_tabs) do
    content_lines
    |> Enum.with_index()
    |> Enum.reduce_while({-1, false}, fn {line, i}, _acc ->
      check_line = if strip_tabs, do: String.replace_leading(line, "\t", ""), else: line

      if check_line == delimiter do
        {:halt, {i, false}}
      else
        # PST_EOFTOKEN-like: delimiter followed immediately by shell operator
        if String.length(check_line) > String.length(delimiter) and
             String.starts_with?(check_line, delimiter) do
          char_after = String.at(check_line, String.length(delimiter))

          if char_after != nil and Regex.match?(~r/^[)}`|&;(<>]$/, char_after) do
            {:halt, {-1, true}}
          else
            {:cont, {-1, false}}
          end
        else
          {:cont, {-1, false}}
        end
      end
    end)
  end

  defp apply_extractions(command, heredoc_matches) do
    # Filter to top-level heredocs (skip nested ones inside a heredoc body)
    top_level =
      Enum.filter(heredoc_matches, fn candidate ->
        not Enum.any?(heredoc_matches, fn other ->
          other != candidate and
            candidate.operator_start_index > other.content_start_index and
            candidate.operator_start_index < other.content_end_index
        end)
      end)

    if top_level == [] do
      %{processed_command: command, heredocs: %{}}
    else
      # Reject if any two heredocs share a content_start_index
      content_starts = Enum.map(top_level, & &1.content_start_index)

      if length(Enum.uniq(content_starts)) < length(content_starts) do
        %{processed_command: command, heredocs: %{}}
      else
        salt = generate_placeholder_salt()

        # Sort descending by content_end_index so right-to-left replacement
        # keeps earlier indices stable
        sorted = Enum.sort_by(top_level, & &1.content_end_index, :desc)

        {processed, heredocs} =
          sorted
          |> Enum.with_index()
          |> Enum.reduce({command, %{}}, fn {info, index}, {cmd, hdocs} ->
            placeholder_index = length(sorted) - 1 - index

            placeholder =
              "#{@heredoc_placeholder_prefix}#{placeholder_index}_#{salt}#{@heredoc_placeholder_suffix}"

            # Replace the heredoc operator + body region with the placeholder
            new_cmd =
              String.slice(cmd, 0, info.operator_start_index) <>
                placeholder <>
                String.slice(
                  cmd,
                  info.operator_end_index,
                  info.content_start_index - info.operator_end_index
                ) <>
                String.slice(
                  cmd,
                  info.content_end_index,
                  String.length(cmd) - info.content_end_index
                )

            {new_cmd, Map.put(hdocs, placeholder, info)}
          end)

        %{processed_command: processed, heredocs: heredocs}
      end
    end
  end

  defp restore_heredocs_in_string(text, heredocs) do
    Enum.reduce(heredocs, text, fn {placeholder, info}, acc ->
      String.replace(acc, placeholder, info.full_text)
    end)
  end

  defp advance_scan(command, state, target) do
    do_advance_scan(command, state, target)
  end

  defp do_advance_scan(_command, state, target) when state.scan_pos >= target, do: state

  defp do_advance_scan(command, state, target) do
    ch = String.at(command, state.scan_pos)
    new_state = update_scan_state(%{state | scan_pos: state.scan_pos + 1}, ch)
    do_advance_scan(command, new_state, target)
  end

  defp update_scan_state(state, ch) do
    # Any newline clears comment state
    state = if ch == "\n", do: %{state | in_comment: false}, else: state

    cond do
      state.in_single ->
        if ch == "'", do: %{state | in_single: false}, else: state

      state.in_double ->
        if state.dq_escape_next do
          %{state | dq_escape_next: false}
        else
          cond do
            ch == "\\" -> %{state | dq_escape_next: true}
            ch == "\"" -> %{state | in_double: false}
            true -> state
          end
        end

      true ->
        cond do
          ch == "\\" ->
            %{state | pending_backslashes: state.pending_backslashes + 1}

          rem(state.pending_backslashes, 2) == 1 ->
            %{state | pending_backslashes: 0}

          ch == "'" ->
            %{state | in_single: true, pending_backslashes: 0}

          ch == "\"" ->
            %{state | in_double: true, pending_backslashes: 0}

          not state.in_comment and ch == "#" ->
            %{state | in_comment: true, pending_backslashes: 0}

          true ->
            %{state | pending_backslashes: 0}
        end
    end
  end
end
