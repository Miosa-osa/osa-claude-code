defmodule ClaudeCode.Tools.Bash.ModeValidation do
  @moduledoc """
  Mode-based permission validation for Bash commands.

  Ported from: src/tools/BashTool/modeValidation.ts

  In `accept_edits` mode certain filesystem commands are auto-allowed
  without the normal user-approval prompt so that automated edit workflows
  (e.g. sub-agents) are not blocked on interactive prompts.

  ## Allowed commands in accept_edits mode

  #{Enum.map(~w[mkdir touch rm rmdir mv cp sed], &"  - `#{&1}`\n") |> Enum.join()}

  All other commands and all other permission modes fall through to the
  standard permission-check pipeline.
  """

  @accept_edits_allowed_commands ~w[
    mkdir
    touch
    rm
    rmdir
    mv
    cp
    sed
  ]

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Returns the list of commands that are auto-allowed in `:accept_edits` mode.
  """
  @spec auto_allowed_commands(:accept_edits | atom()) :: [String.t()]
  def auto_allowed_commands(:accept_edits), do: @accept_edits_allowed_commands
  def auto_allowed_commands(_mode), do: []

  @doc """
  Check whether the given `command` (or any sub-command when chained with `&&`
  / `;` / `||`) should be auto-allowed based on the current `mode`.

  Returns one of:
  - `:allow`      — mode-specific auto-allow applies
  - `:ask`        — mode-specific ask policy applies
  - `:passthrough` — no mode-specific handling; fall through to normal checks
  """
  @spec check(String.t(), atom()) ::
          :allow | {:ask, String.t()} | :passthrough
  def check(_command, :bypass_permissions), do: :passthrough
  def check(_command, :dont_ask), do: :passthrough

  def check(command, mode) do
    subcommands = split_command(command)

    result =
      Enum.find_value(subcommands, :passthrough, fn cmd ->
        case validate_command_for_mode(cmd, mode) do
          :passthrough -> nil
          other -> other
        end
      end)

    result
  end

  # ── Private ─────────────────────────────────────────────────────────────

  defp validate_command_for_mode(cmd, :accept_edits) do
    base = base_command(cmd)

    if base in @accept_edits_allowed_commands do
      :allow
    else
      :passthrough
    end
  end

  defp validate_command_for_mode(_cmd, _mode), do: :passthrough

  # Split a command string on &&, ||, and ; to get individual sub-commands.
  # Naive implementation: does not handle quoted operators.
  defp split_command(command) do
    command
    |> String.split(~r/&&|\|\||;/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Extract the base command name, skipping leading VAR=value assignments.
  defp base_command(cmd) do
    cmd
    |> String.split(~r/\s+/, trim: true)
    |> Enum.drop_while(&String.match?(&1, ~r/^[A-Za-z_]\w*=/))
    |> List.first("")
    |> Path.basename()
  end
end
