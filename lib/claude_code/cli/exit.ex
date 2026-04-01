defmodule ClaudeCode.CLI.Exit do
  @moduledoc """
  CLI exit helpers for subcommand handlers.

  Ported from: src/cli/exit.ts

  Consolidates the "print + exit" pattern used across all `claude mcp *` /
  `claude plugin *` / `claude auth *` subcommand handlers.

  ## Usage

      import ClaudeCode.CLI.Exit

      def handle(%{json: true} = _opts) do
        cliOk(Jason.encode!(%{status: "ok"}))
      end

      def handle_unknown do
        cli_error("Unknown subcommand")
      end
  """

  @doc """
  Write an optional error message to stderr and halt the VM with exit code 1.

  Corresponds to `cliError` in the TypeScript source.
  """
  @spec cli_error(String.t() | nil) :: no_return()
  def cli_error(msg \\ nil) do
    if msg, do: IO.puts(:stderr, msg)
    System.halt(1)
  end

  @doc """
  Write an optional message to stdout and halt the VM with exit code 0.

  Corresponds to `cliOk` in the TypeScript source.
  """
  @spec cli_ok(String.t() | nil) :: no_return()
  def cli_ok(msg \\ nil) do
    if msg, do: IO.write(:stdio, msg <> "\n")
    System.halt(0)
  end
end
