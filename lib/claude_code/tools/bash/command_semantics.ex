defmodule ClaudeCode.Tools.Bash.CommandSemantics do
  @moduledoc """
  Command exit-code semantic interpretation.

  Ported from: src/tools/BashTool/commandSemantics.ts

  Many commands use exit codes to convey information beyond pass/fail.
  For example, `grep` returns 1 when no matches are found — that is not
  an error condition.  Without this module the BashTool would report a
  spurious failure for `grep foo bar.txt` when no lines match.

  ## Usage

      iex> ClaudeCode.Tools.Bash.CommandSemantics.interpret("grep foo file", 1, "", "")
      %{is_error: false, message: "No matches found"}

      iex> ClaudeCode.Tools.Bash.CommandSemantics.interpret("cat file", 1, "", "")
      %{is_error: true, message: "Command failed with exit code 1"}
  """

  @type result :: %{is_error: boolean(), message: String.t() | nil}

  # Per-command semantic rules.
  # Each entry is {base_command, semantic_fn/3} where semantic_fn receives
  # (exit_code, stdout, stderr) and returns a %{is_error:, message:} map.
  @command_semantics %{
    # grep / ripgrep: 0=matches, 1=no matches, ≥2=error
    "grep" => :grep_semantic,
    "rg" => :grep_semantic,

    # find: 0=ok, 1=partial (some dirs inaccessible), ≥2=error
    "find" => :find_semantic,

    # diff: 0=no differences, 1=differences found, ≥2=error
    "diff" => :diff_semantic,

    # test / [ : 0=true, 1=false, ≥2=error
    "test" => :test_semantic,
    "[" => :test_semantic
  }

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Interpret the result of a command invocation.

  Returns a map with:
    - `:is_error` — whether the result represents an error condition
    - `:message` — optional human-readable message (nil if not applicable)
  """
  @spec interpret(
          command :: String.t(),
          exit_code :: integer(),
          stdout :: String.t(),
          stderr :: String.t()
        ) :: result()
  def interpret(command, exit_code, stdout, stderr) do
    base = heuristically_extract_base_command(command)

    case Map.get(@command_semantics, base) do
      nil -> default_semantic(exit_code, stdout, stderr)
      atom -> apply(__MODULE__, atom, [exit_code, stdout, stderr])
    end
  end

  @doc false
  def grep_semantic(exit_code, _stdout, _stderr) do
    %{
      is_error: exit_code >= 2,
      message: if(exit_code == 1, do: "No matches found", else: nil)
    }
  end

  @doc false
  def find_semantic(exit_code, _stdout, _stderr) do
    %{
      is_error: exit_code >= 2,
      message:
        if(exit_code == 1, do: "Some directories were inaccessible", else: nil)
    }
  end

  @doc false
  def diff_semantic(exit_code, _stdout, _stderr) do
    %{
      is_error: exit_code >= 2,
      message: if(exit_code == 1, do: "Files differ", else: nil)
    }
  end

  @doc false
  def test_semantic(exit_code, _stdout, _stderr) do
    %{
      is_error: exit_code >= 2,
      message: if(exit_code == 1, do: "Condition is false", else: nil)
    }
  end

  # ── Private ─────────────────────────────────────────────────────────────

  defp default_semantic(exit_code, _stdout, _stderr) do
    %{
      is_error: exit_code != 0,
      message:
        if(exit_code != 0,
          do: "Command failed with exit code #{exit_code}",
          else: nil
        )
    }
  end

  # Extract the last command token (after pipes) — that token's exit code
  # determines the pipeline's exit code in most shells.
  defp heuristically_extract_base_command(command) do
    command
    |> split_on_operators()
    |> List.last(command)
    |> extract_base_command()
  end

  # Split on |, &&, ||, ; to get individual command segments.
  defp split_on_operators(command) do
    command
    |> String.split(~r/\|{1,2}|&&|;/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Extract the very first word (binary name) of a single command string,
  # skipping leading VAR=value environment assignments.
  defp extract_base_command(cmd) do
    cmd
    |> String.split(~r/\s+/, trim: true)
    |> Enum.drop_while(&String.match?(&1, ~r/^[A-Za-z_]\w*=/))
    |> List.first("")
    |> Path.basename()
  end
end
