defmodule ClaudeCode.Utils.Bash.ShellQuoting do
  @moduledoc """
  Shell command quoting utilities.

  Ported from `src/utils/bash/shellQuoting.ts`.

  Provides:
  * `quote_shell_command/2` — quote a command for passing to a shell
  * `has_stdin_redirect/1` — detect existing `< file` in a command
  * `should_add_stdin_redirect/1` — check if `/dev/null` stdin redirect can be added
  * `rewrite_windows_null_redirect/1` — rewrite `>nul` → `>/dev/null`
  """

  alias ClaudeCode.Utils.Bash.ShellQuote

  # Regex matching heredoc start syntax (<<, <<-, with optional quoted or bare delimiter)
  @heredoc_re ~r/<<-?\s*(?:(['"]?)(\w+)\1|\\(\w+))/

  # Matches bit-shift patterns that are NOT heredocs
  @bitshift_re ~r/\d\s*<<\s*\d/
  @bitshift_bracket_re ~r/\[\[\s*\d+\s*<<\s*\d+\s*\]\]/
  @arith_shift_re ~r/\$\(\(.*<<.*\)\)/

  # Stdin redirect: `< file` but not `<<` or `<(`
  @stdin_redirect_re ~r/(?:^|[\s;&|])<(?![<(])\s*\S+/

  # Windows >nul redirect
  @nul_redirect_re ~r/(\d?&?>+\s*)[Nn][Uu][Ll](?=\s|$|[|&;)\n])/

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Quote a shell command appropriately, preserving heredocs and multiline strings.

  When `add_stdin_redirect` is `true` (default), appends `< /dev/null` to redirect
  stdin away from the terminal. This is skipped for heredocs (which provide their
  own input).
  """
  @spec quote_shell_command(String.t(), boolean()) :: String.t()
  def quote_shell_command(command, add_stdin_redirect \\ true) do
    if contains_heredoc(command) or contains_multiline_string(command) do
      # For heredocs and multiline strings, use single-quote wrapping
      escaped = String.replace(command, "'", "'\"'\"'")
      quoted = "'#{escaped}'"

      if contains_heredoc(command) do
        # Don't add stdin redirect for heredocs — they provide their own input
        quoted
      else
        if add_stdin_redirect do
          "#{quoted} < /dev/null"
        else
          quoted
        end
      end
    else
      if add_stdin_redirect do
        ShellQuote.quote([command, "<", "/dev/null"])
      else
        ShellQuote.quote([command])
      end
    end
  end

  @doc """
  Detect if a command already has a stdin redirect (`< file`).

  Matches patterns like `< file`, `</path/to/file`, `< /dev/null`.
  Does NOT match `<<EOF` (heredoc) or `<(process substitution)`.
  """
  @spec has_stdin_redirect(String.t()) :: boolean()
  def has_stdin_redirect(command) do
    Regex.match?(@stdin_redirect_re, command)
  end

  @doc """
  Check if a stdin redirect (`< /dev/null`) can be safely added to a command.

  Returns `false` for heredoc commands (would interfere with the heredoc
  terminator) or commands that already have a stdin redirect.
  """
  @spec should_add_stdin_redirect(String.t()) :: boolean()
  def should_add_stdin_redirect(command) do
    not contains_heredoc(command) and not has_stdin_redirect(command)
  end

  @doc """
  Rewrite Windows CMD-style `>nul` redirects to POSIX `/dev/null`.

  The model occasionally generates `2>nul` or `>nul` which creates a literal
  file named `nul` on Git Bash (Windows reserved device name). This function
  rewrites those to `>/dev/null`.

  Matches: `>nul`, `> NUL`, `2>nul`, `&>nul`, `>>nul` (case-insensitive).
  Does NOT match: `>null`, `>nullable`, `>nul.txt`, `cat nul.txt`.
  """
  @spec rewrite_windows_null_redirect(String.t()) :: String.t()
  def rewrite_windows_null_redirect(command) do
    Regex.replace(@nul_redirect_re, command, "\\1/dev/null")
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp contains_heredoc(command) do
    # Exclude bit-shift operators
    if Regex.match?(@bitshift_re, command) or
         Regex.match?(@bitshift_bracket_re, command) or
         Regex.match?(@arith_shift_re, command) do
      false
    else
      Regex.match?(@heredoc_re, command)
    end
  end

  defp contains_multiline_string(command) do
    single_quote_ml = ~r/'(?:[^'\\]|\\.)*\n(?:[^'\\]|\\.)*'/
    double_quote_ml = ~r/"(?:[^"\\]|\\.)*\n(?:[^"\\]|\\.)*"/
    Regex.match?(single_quote_ml, command) or Regex.match?(double_quote_ml, command)
  end
end
