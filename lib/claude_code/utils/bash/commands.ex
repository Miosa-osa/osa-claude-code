defmodule ClaudeCode.Utils.Bash.Commands do
  @moduledoc """
  High-level bash command splitting and quoting utilities.

  Ported from `src/utils/bash/commands.ts`.

  Provides:
  * `split_command_with_operators/1` — split a command string into tokens
    (words, operators, etc.) with heredoc extraction and quote preservation.
  * `split_command_deprecated/1` — legacy path that further strips redirections.
  * `filter_control_operators/1` — remove shell operator tokens from a list.
  * `is_help_command/1` — detect simple `cmd --help` commands.
  * `is_command_list/1` — check if a command is a safe list of commands.

  ## Security

  Placeholder strings are generated with a random salt to prevent injection
  attacks where a malicious command contains the literal placeholder text.
  """

  alias ClaudeCode.Utils.Bash.Heredoc
  alias ClaudeCode.Utils.Bash.ShellQuote

  # Standard stream file descriptors
  @allowed_file_descriptors ~w(0 1 2)

  # Control operators that split commands
  @command_list_separators ~w(&& || ; ;; |)

  # All supported control operators
  @all_supported_control_operators @command_list_separators ++ ~w(>& > >>)

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type split_token :: String.t() | {:op, String.t()} | {:comment, String.t()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Split a command string into individual tokens including operators.

  Returns a list of strings where each element is either a command fragment or
  a shell operator (`&&`, `||`, `|`, `;`, `>`, `>>`, `>&`).

  Handles:
  * Heredoc extraction and restoration
  * Backslash-continuation line joining
  * Quote placeholder injection to preserve quote characters
  * Graceful fallback for malformed input
  """
  @spec split_command_with_operators(String.t()) :: [String.t()]
  def split_command_with_operators(command) do
    placeholders = generate_placeholders()

    # Extract heredocs before parsing
    %{processed_command: processed, heredocs: heredocs} = Heredoc.extract_heredocs(command)

    # Join backslash-continuation lines
    joined = join_continuation_lines(processed)
    original_joined = join_continuation_lines(command)

    # Inject quote placeholders to prevent shell-quote from stripping them
    modified =
      joined
      |> String.replace("\"", "\"#{placeholders.double_quote}")
      |> String.replace("'", "'#{placeholders.single_quote}")
      |> String.replace("\n", "\n#{placeholders.new_line}\n")
      |> String.replace("\\(", placeholders.escaped_open_paren)
      |> String.replace("\\)", placeholders.escaped_close_paren)

    case ShellQuote.try_parse_shell_command(modified, fn name -> "$#{name}" end) do
      {:error, _} ->
        [original_joined]

      {:ok, []} ->
        []

      {:ok, tokens} ->
        try do
          # Step 1: Collapse adjacent strings and globs
          collapsed = collapse_tokens(tokens, placeholders.new_line)

          # Step 2: Map tokens to strings
          string_parts =
            collapsed
            |> Enum.map(&token_to_string(&1, placeholders))
            |> Enum.reject(&is_nil/1)

          # Step 3: Restore placeholders
          restored =
            Enum.map(string_parts, fn part ->
              part
              |> String.replace(placeholders.single_quote, "'")
              |> String.replace(placeholders.double_quote, "\"")
              |> String.replace("\n#{placeholders.new_line}\n", "\n")
              |> String.replace(placeholders.escaped_open_paren, "\\(")
              |> String.replace(placeholders.escaped_close_paren, "\\)")
            end)

          # Step 4: Restore heredocs
          Heredoc.restore_heredocs(restored, heredocs)
        rescue
          _ -> [original_joined]
        end
    end
  end

  @doc """
  Extract output redirections from a command string.

  Returns a map with:
  * `command_without_redirections` — the command with `>` / `>>` redirections removed
  * `redirections` — list of `%{target: String.t(), operator: :gt | :gtgt}` maps
  * `has_dangerous_redirection` — `true` if the command could not be fully parsed
    or if a redirect target contains shell expansions (variables, globs, etc.)

  ## Security

  This function is FAIL-CLOSED: when shell-quote cannot parse the command
  (e.g. after heredoc extraction), `has_dangerous_redirection` is set to
  `true` and `redirections` is empty. Callers MUST treat this as dangerous.

  NOTE: The full security-critical implementation (handling ZSH force-clobber
  `>!`, `>|`, FD redirections, dangerous expansion detection, subshell
  redirection tracking) has not yet been ported. This stub is fail-closed:
  it returns `has_dangerous_redirection: true` when any `>` is present.
  """
  @spec extract_output_redirections(String.t()) :: %{
          command_without_redirections: String.t(),
          redirections: list(map()),
          has_dangerous_redirection: boolean()
        }
  def extract_output_redirections(command) do
    # TODO: Port the full extractOutputRedirections from commands.ts.
    # That implementation handles: heredoc extraction, line-continuation
    # joining, ZSH force-clobber (>!, >|), FD redirections, dangerous
    # expansion detection ($ % ` * ? [ { ! = ~), and subshell redirect tracking.
    #
    # For now: fail-closed. If any `>` exists, mark as dangerous and return
    # the original command unchanged with no extracted redirections.
    if String.contains?(command, ">") do
      %{
        command_without_redirections: command,
        redirections: [],
        has_dangerous_redirection: true
      }
    else
      %{
        command_without_redirections: command,
        redirections: [],
        has_dangerous_redirection: false
      }
    end
  end

  @doc """
  Remove shell control operator tokens from a list of command parts.
  """
  @spec filter_control_operators([String.t()]) :: [String.t()]
  def filter_control_operators(parts) do
    Enum.reject(parts, &(&1 in @all_supported_control_operators))
  end

  @doc """
  Legacy command splitter. Splits a command and strips output redirections.

  Only used when tree-sitter is unavailable. The primary gate is
  `ClaudeCode.Utils.Bash.Ast.parse_for_security/1`.
  """
  @spec split_command_deprecated(String.t()) :: [String.t()]
  def split_command_deprecated(command) do
    parts = split_command_with_operators(command)
    parts = strip_redirections(parts)
    filter_control_operators(Enum.reject(parts, &is_nil/1))
  end

  @doc """
  Check if a command is a simple `cmd --help` invocation.

  Help commands are read-only and safe. Returns `true` if:
  * Command ends with `--help`
  * No other flags present
  * All non-flag tokens are simple alphanumeric identifiers
  """
  @spec is_help_command(String.t()) :: boolean()
  def is_help_command(command) do
    trimmed = String.trim(command)

    cond do
      not String.ends_with?(trimmed, "--help") ->
        false

      String.contains?(trimmed, "\"") or String.contains?(trimmed, "'") ->
        false

      true ->
        case ShellQuote.try_parse_shell_command(trimmed) do
          {:error, _} ->
            false

          {:ok, tokens} ->
            check_help_tokens(tokens)
        end
    end
  end

  @doc """
  Check if a command is a safe list of commands (no unsafe operators).

  Returns `true` only if all operators are in `@command_list_separators` or
  are simple `>` / `>>` / `>&` redirections.
  """
  @spec is_command_list(String.t()) :: boolean()
  def is_command_list(command) do
    placeholders = generate_placeholders()
    %{processed_command: processed} = Heredoc.extract_heredocs(command)

    modified =
      processed
      |> String.replace("\"", "\"#{placeholders.double_quote}")
      |> String.replace("'", "'#{placeholders.single_quote}")

    case ShellQuote.try_parse_shell_command(modified, fn name -> "$#{name}" end) do
      {:error, _} -> false
      {:ok, tokens} -> all_safe_tokens?(tokens)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: placeholder generation
  # ---------------------------------------------------------------------------

  defp generate_placeholders do
    salt = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

    %{
      single_quote: "__SINGLE_QUOTE_#{salt}__",
      double_quote: "__DOUBLE_QUOTE_#{salt}__",
      new_line: "__NEW_LINE_#{salt}__",
      escaped_open_paren: "__ESCAPED_OPEN_PAREN_#{salt}__",
      escaped_close_paren: "__ESCAPED_CLOSE_PAREN_#{salt}__"
    }
  end

  # ---------------------------------------------------------------------------
  # Private: line continuation joining
  # ---------------------------------------------------------------------------

  defp join_continuation_lines(command) do
    Regex.replace(~r/\\+\n/, command, fn match ->
      # Count backslashes (match length - 1 for the newline)
      bs_count = String.length(match) - 1

      if rem(bs_count, 2) == 1 do
        # Odd backslashes: last one escapes newline — remove both, keep rest
        String.duplicate("\\", bs_count - 1)
      else
        match
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Private: token collapsing
  # ---------------------------------------------------------------------------

  defp collapse_tokens(tokens, new_line_placeholder) do
    Enum.reduce(tokens, [], fn token, acc ->
      case token do
        text when is_binary(text) ->
          case List.last(acc) do
            prev when is_binary(prev) ->
              if text == new_line_placeholder do
                # Newline — terminate previous string, start new "command"
                acc ++ [nil]
              else
                # Concatenate adjacent strings
                List.replace_at(acc, length(acc) - 1, prev <> " " <> text)
              end

            _ ->
              acc ++ [text]
          end

        {:op, "glob", pattern} ->
          case List.last(acc) do
            prev when is_binary(prev) ->
              List.replace_at(acc, length(acc) - 1, prev <> " " <> pattern)

            _ ->
              acc ++ [pattern]
          end

        other ->
          acc ++ [other]
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Private: token to string mapping
  # ---------------------------------------------------------------------------

  defp token_to_string(nil, _placeholders), do: nil

  defp token_to_string(text, _placeholders) when is_binary(text), do: text

  defp token_to_string({:comment, comment}, placeholders) do
    cleaned =
      comment
      |> String.replace("\"#{placeholders.double_quote}", placeholders.double_quote)
      |> String.replace("'#{placeholders.single_quote}", placeholders.single_quote)

    "#" <> cleaned
  end

  defp token_to_string({:op, "glob", pattern}, _placeholders), do: pattern

  defp token_to_string({:op, op}, _placeholders), do: op

  defp token_to_string(_, _placeholders), do: nil

  # ---------------------------------------------------------------------------
  # Private: redirection stripping
  # ---------------------------------------------------------------------------

  defp strip_redirections(parts) do
    parts_arr = parts |> Enum.with_index() |> Map.new(fn {v, k} -> {k, v} end)

    {parts_arr, _} =
      0..(map_size(parts_arr) - 1)
      |> Enum.reduce({parts_arr, nil}, fn i, {arr, _} ->
        part = Map.get(arr, i)

        if part in [">&", ">", ">>"] do
          prev = Map.get(arr, i - 1) |> to_stripped_prev()
          next = (Map.get(arr, i + 1) || "") |> String.trim()
          after_next = (Map.get(arr, i + 2) || "") |> String.trim()

          {should_strip, strip_third, effective_next} =
            compute_strip_decision(part, prev, next, after_next)

          arr =
            if should_strip do
              arr = strip_fd_from_prev(arr, i - 1)
              arr = Map.put(arr, i, nil)
              arr = Map.put(arr, i + 1, nil)
              if strip_third, do: Map.put(arr, i + 2, nil), else: arr
            else
              arr
            end

          {arr, effective_next}
        else
          {arr, nil}
        end
      end)

    0..(map_size(parts_arr) - 1)
    |> Enum.map(&Map.get(parts_arr, &1))
    |> Enum.reject(&is_nil/1)
  end

  defp to_stripped_prev(nil), do: nil
  defp to_stripped_prev(s), do: String.trim(s)

  defp is_static_redirect_target(target) do
    cond do
      Regex.match?(~r/[\s'"]/, target) -> false
      target == "" -> false
      String.starts_with?(target, "#") -> false
      String.starts_with?(target, "!") -> false
      String.starts_with?(target, "=") -> false
      String.contains?(target, "$") -> false
      String.contains?(target, "`") -> false
      String.contains?(target, "*") -> false
      String.contains?(target, "?") -> false
      String.contains?(target, "[") -> false
      String.contains?(target, "{") -> false
      String.contains?(target, "~") -> false
      String.contains?(target, "(") -> false
      String.contains?(target, "<") -> false
      String.starts_with?(target, "&") -> false
      true -> true
    end
  end

  defp compute_strip_decision(part, _prev, next, after_next) do
    # Detect FD-suffix pattern: next ends with ` <FD>` and after_next is redirect
    {effective_next, _had_suffix} =
      if part in [">", ">>"] and String.length(next) >= 3 do
        last_char = String.last(next)
        second_to_last = String.at(next, String.length(next) - 2)

        if second_to_last == " " and last_char in @allowed_file_descriptors and
             after_next in [">", ">>", ">&"] do
          {String.slice(next, 0, String.length(next) - 2), true}
        else
          {next, false}
        end
      else
        {next, false}
      end

    should_strip =
      cond do
        part == ">&" and next in @allowed_file_descriptors ->
          true

        part == ">" and next == "&" and after_next in @allowed_file_descriptors ->
          true

        part == ">" and String.starts_with?(next, "&") and String.length(next) > 1 and
            String.slice(next, 1, String.length(next) - 1) in @allowed_file_descriptors ->
          true

        part in [">", ">>"] and is_static_redirect_target(effective_next) ->
          true

        true ->
          false
      end

    strip_third = part == ">" and next == "&" and after_next in @allowed_file_descriptors
    {should_strip, strip_third, effective_next}
  end

  defp strip_fd_from_prev(arr, idx) when idx < 0, do: arr

  defp strip_fd_from_prev(arr, idx) do
    prev = Map.get(arr, idx)

    if prev != nil and String.length(prev) >= 3 do
      last = String.last(prev)
      second_to_last = String.at(prev, String.length(prev) - 2)

      if second_to_last == " " and last in @allowed_file_descriptors do
        Map.put(arr, idx, String.slice(prev, 0, String.length(prev) - 2))
      else
        arr
      end
    else
      arr
    end
  end

  # ---------------------------------------------------------------------------
  # Private: help command detection
  # ---------------------------------------------------------------------------

  defp check_help_tokens(tokens) do
    found_help =
      tokens
      |> Enum.reduce_while(false, fn token, found ->
        case token do
          text when is_binary(text) ->
            cond do
              text == "--help" -> {:cont, true}
              String.starts_with?(text, "-") -> {:halt, :bad_flag}
              not Regex.match?(~r/^[a-zA-Z0-9]+$/, text) -> {:halt, :bad_token}
              true -> {:cont, found}
            end

          _ ->
            {:cont, found}
        end
      end)

    found_help == true
  end

  # ---------------------------------------------------------------------------
  # Private: command list validation
  # ---------------------------------------------------------------------------

  defp all_safe_tokens?(tokens) do
    tokens
    |> Enum.with_index()
    |> Enum.all?(fn {token, i} ->
      case token do
        text when is_binary(text) -> true
        {:comment, _} -> false
        {:op, "glob", _} -> true
        {:op, op} when op in @command_list_separators -> true
        {:op, ">&"} ->
          # Check next token is a safe file descriptor
          next = Enum.at(tokens, i + 1)
          is_binary(next) and String.trim(next) in @allowed_file_descriptors

        {:op, ">"} -> true
        {:op, ">>"} -> true
        _ -> false
      end
    end)
  end
end
