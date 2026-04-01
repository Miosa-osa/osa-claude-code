defmodule ClaudeCode.Utils.Bash.ShellCompletion do
  @moduledoc """
  Shell completion utilities for the prompt input.

  Ported from `src/utils/bash/shellCompletion.ts`.

  Provides `get_shell_completions/3` which runs a completion command in the
  user's shell (bash or zsh) and returns a list of suggestion items.

  ## Completion types

  * `:command` — complete a bare command name using `compgen -c` / zsh `${(k)commands}`
  * `:variable` — complete a shell variable using `compgen -v` / zsh `${(k)parameters}`
  * `:file` — complete a file/directory path using `compgen -f` / zsh globs

  ## Shell support

  Only `bash` and `zsh` are supported (matches `Shell.ts`). Other shells
  return an empty list.

  ## Dependency

  Actual command execution is delegated to `ClaudeCode.Utils.Shell.Exec.exec/4`.
  When that module is unavailable the function returns an empty list.
  """

  alias ClaudeCode.Utils.Bash.ShellQuote

  # ---------------------------------------------------------------------------
  # Constants
  # ---------------------------------------------------------------------------

  @max_completions 15
  @completion_timeout_ms 1_000
  @command_operators ~w(| || && ;)

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type completion_type :: :command | :variable | :file

  @type suggestion_item :: %{
          id: String.t(),
          display_text: String.t(),
          description: nil,
          metadata: map()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Get shell completions for the given `input` at `cursor_offset`.

  Returns a list of `suggestion_item()` maps. Returns an empty list when:
  * The shell type is not bash or zsh
  * The derived prefix is empty
  * The shell execution fails
  * Any other error occurs
  """
  @spec get_shell_completions(String.t(), non_neg_integer(), reference() | nil) ::
          [suggestion_item()]
  def get_shell_completions(input, cursor_offset, abort_signal \\ nil) do
    shell_type = get_shell_type()

    if shell_type not in ["bash", "zsh"] do
      []
    else
      try do
        case parse_input_context(input, cursor_offset) do
          %{prefix: ""} ->
            []

          %{prefix: prefix, completion_type: completion_type} ->
            completions = get_completions_for_shell(shell_type, prefix, completion_type, abort_signal)
            Enum.map(completions, fn suggestion ->
              %{suggestion | metadata: Map.put(suggestion.metadata, :input_snapshot, input)}
            end)
        end
      rescue
        _ -> []
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: input context parsing
  # ---------------------------------------------------------------------------

  defp parse_input_context(input, cursor_offset) do
    before_cursor = String.slice(input, 0, cursor_offset)

    # Check for variable prefix before shell-quote expansion
    case Regex.run(~r/\$[a-zA-Z_][a-zA-Z0-9_]*$/, before_cursor) do
      [var_match] ->
        %{prefix: var_match, completion_type: :variable}

      nil ->
        parse_with_shell_quote(before_cursor)
    end
  end

  defp parse_with_shell_quote(before_cursor) do
    case ClaudeCode.Utils.Bash.ShellQuote.try_parse_shell_command(before_cursor) do
      {:error, _} ->
        # Fallback: simple whitespace split
        tokens = String.split(before_cursor, ~r/\s+/, trim: false)
        prefix = List.last(tokens) || ""
        is_first = length(tokens) == 1 and not String.contains?(before_cursor, " ")
        completion_type = if is_first, do: :command, else: completion_type_from_prefix(prefix)
        %{prefix: prefix, completion_type: completion_type}

      {:ok, tokens} ->
        last_token = find_last_string_token(tokens)

        if is_nil(last_token) do
          # No string token — check if after an operator
          last = List.last(tokens)
          completion_type = if last && is_command_operator?(last), do: :command, else: :command
          %{prefix: "", completion_type: completion_type}
        else
          if String.ends_with?(before_cursor, " ") do
            # Trailing space: user is starting a new argument
            %{prefix: "", completion_type: :file}
          else
            base_type = completion_type_from_prefix(last_token.token)

            completion_type =
              if base_type in [:variable, :file] do
                base_type
              else
                if new_command_context?(tokens, last_token.index), do: :command, else: :file
              end

            %{prefix: last_token.token, completion_type: completion_type}
          end
        end
    end
  end

  defp find_last_string_token(tokens) do
    tokens
    |> Enum.with_index()
    |> Enum.filter(fn {token, _} -> is_binary(token) end)
    |> List.last()
    |> case do
      nil -> nil
      {token, index} -> %{token: token, index: index}
    end
  end

  defp is_command_operator?(token) do
    case token do
      {:op, op} -> op in @command_operators
      _ -> false
    end
  end

  defp new_command_context?(tokens, current_index) do
    if current_index == 0 do
      true
    else
      prev = Enum.at(tokens, current_index - 1)
      prev != nil and is_command_operator?(prev)
    end
  end

  defp completion_type_from_prefix(prefix) do
    cond do
      String.starts_with?(prefix, "$") -> :variable
      String.contains?(prefix, "/") -> :file
      String.starts_with?(prefix, "~") -> :file
      String.starts_with?(prefix, ".") -> :file
      true -> :command
    end
  end

  # ---------------------------------------------------------------------------
  # Private: completion command generation
  # ---------------------------------------------------------------------------

  defp get_bash_completion_command(prefix, :variable) do
    var_name = String.slice(prefix, 1, String.length(prefix) - 1)
    "compgen -v #{ShellQuote.quote([var_name])} 2>/dev/null"
  end

  defp get_bash_completion_command(prefix, :file) do
    "compgen -f #{ShellQuote.quote([prefix])} 2>/dev/null | head -#{@max_completions} | while IFS= read -r f; do [ -d \"$f\" ] && echo \"$f/\" || echo \"$f \"; done"
  end

  defp get_bash_completion_command(prefix, :command) do
    "compgen -c #{ShellQuote.quote([prefix])} 2>/dev/null"
  end

  defp get_zsh_completion_command(prefix, :variable) do
    var_name = String.slice(prefix, 1, String.length(prefix) - 1)
    "print -rl -- ${(k)parameters[(I)#{ShellQuote.quote([var_name])}*]} 2>/dev/null"
  end

  defp get_zsh_completion_command(prefix, :file) do
    "for f in #{ShellQuote.quote([prefix])}*(N[1,#{@max_completions}]); do [[ -d \"$f\" ]] && echo \"$f/\" || echo \"$f \"; done"
  end

  defp get_zsh_completion_command(prefix, :command) do
    "print -rl -- ${(k)commands[(I)#{ShellQuote.quote([prefix])}*]} 2>/dev/null"
  end

  # ---------------------------------------------------------------------------
  # Private: shell execution
  # ---------------------------------------------------------------------------

  defp get_completions_for_shell(shell_type, prefix, completion_type, abort_signal) do
    command =
      case shell_type do
        "bash" -> get_bash_completion_command(prefix, completion_type)
        "zsh" -> get_zsh_completion_command(prefix, completion_type)
        _ -> nil
      end

    if is_nil(command) do
      []
    else
      run_completion_command(command, abort_signal, shell_type, completion_type)
    end
  end

  defp run_completion_command(command, _abort_signal, shell_type, completion_type) do
    # Delegate to ClaudeCode.Utils.Shell.Exec when available
    try do
      result =
        ClaudeCode.Utils.Shell.Exec.exec(command, nil, shell_type, %{
          timeout: @completion_timeout_ms
        })

      result.stdout
      |> String.split("\n")
      |> Enum.filter(fn line -> String.trim(line) != "" end)
      |> Enum.take(@max_completions)
      |> Enum.map(fn text ->
        %{
          id: text,
          display_text: text,
          description: nil,
          metadata: %{completion_type: completion_type}
        }
      end)
    rescue
      _ -> []
    end
  end

  defp get_shell_type do
    # Delegate to ClaudeCode.Utils.LocalInstaller.get_shell_type/0 when available
    try do
      ClaudeCode.Utils.LocalInstaller.get_shell_type()
    rescue
      _ ->
        # Fallback: inspect SHELL environment variable
        shell = System.get_env("SHELL") || ""
        cond do
          String.contains?(shell, "zsh") -> "zsh"
          String.contains?(shell, "bash") -> "bash"
          true -> "unknown"
        end
    end
  end
end
