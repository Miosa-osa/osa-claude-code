defmodule ClaudeCode.Utils.Bash.ShellPrefix do
  @moduledoc """
  Shell prefix command formatting utilities.

  Ported from `src/utils/bash/shellPrefix.ts`.

  Provides `format_shell_prefix_command/2` which properly quotes a shell prefix
  string together with a command to execute.

  A shell prefix may be:
  * A bare executable: `"bash"` → `'bash' 'cmd'`
  * An executable + flags: `"/usr/bin/bash -c"` → `'/usr/bin/bash' -c 'cmd'`
  * A Windows path with spaces: `"C:\\Program Files\\Git\\bin\\bash.exe -c"` →
    `'C:\\Program Files\\Git\\bin\\bash.exe' -c 'cmd'`

  The split is performed on the LAST occurrence of ` -` (space-dash) so that
  paths containing hyphens are not split incorrectly.
  """

  alias ClaudeCode.Utils.Bash.ShellQuote

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Format a shell prefix command by properly quoting its components.

  Splits the prefix on the last ` -` to separate the executable path from
  any flags/arguments, then quotes the executable and command individually.

  ## Examples

      iex> format_shell_prefix_command("bash", "echo hi")
      "'bash' 'echo hi'"

      iex> format_shell_prefix_command("/usr/bin/bash -c", "echo hi")
      "'/usr/bin/bash' -c 'echo hi'"

  """
  @spec format_shell_prefix_command(String.t(), String.t()) :: String.t()
  def format_shell_prefix_command(prefix, command) do
    space_before_dash = find_last_space_before_dash(prefix)

    if space_before_dash > 0 do
      exec_path = String.slice(prefix, 0, space_before_dash)
      args = String.slice(prefix, space_before_dash + 1, String.length(prefix))

      "#{ShellQuote.quote([exec_path])} #{args} #{ShellQuote.quote([command])}"
    else
      "#{ShellQuote.quote([prefix])} #{ShellQuote.quote([command])}"
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Find the last position of " -" (space followed by dash) in the string.
  # Returns the byte index of the space character, or -1 if not found.
  defp find_last_space_before_dash(str) do
    # We iterate graphemes to match TypeScript's String.lastIndexOf(' -')
    graphemes = String.graphemes(str)
    len = length(graphemes)

    find_last_space_before_dash_loop(graphemes, len - 2, -1)
  end

  defp find_last_space_before_dash_loop(_graphemes, i, acc) when i < 0, do: acc

  defp find_last_space_before_dash_loop(graphemes, i, _acc) do
    char = Enum.at(graphemes, i)
    next = Enum.at(graphemes, i + 1)

    if char == " " and next == "-" do
      i
    else
      find_last_space_before_dash_loop(graphemes, i - 1, -1)
    end
  end
end
