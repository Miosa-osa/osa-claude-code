defmodule ClaudeCode.Commands.Help do
  @moduledoc """
  Help display command — lists all available commands with their descriptions,
  aliases, and argument hints.

  Ported from: src/commands/help/

  The TS source renders a HelpV2 React component in the terminal. This
  Elixir port produces a formatted plain-text table of commands which is
  suitable for both interactive REPL display and non-interactive `--help`
  output.
  """

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "help"
  def description, do: "Show help and available commands"

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Render a help listing for the given list of command metadata maps.

  Each command map must have at minimum a `:name` and `:description` key.
  Optional keys: `:aliases` (list of strings), `:argument_hint` (string).

  Returns a formatted string suitable for printing.
  """
  @spec run([map()]) :: {:ok, String.t()}
  def run(commands \\ []) do
    visible = Enum.reject(commands, &Map.get(&1, :hidden, false))
    {:ok, format_help(visible)}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Formatting
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Format a list of command maps into a help text block."
  @spec format_help([map()]) :: String.t()
  def format_help(commands) do
    if commands == [] do
      "No commands available."
    else
      # Build rows: ["/name [hint]", "description with aliases"]
      rows =
        Enum.map(commands, fn cmd ->
          name = Map.get(cmd, :name, "")
          hint = Map.get(cmd, :argument_hint)
          aliases = Map.get(cmd, :aliases, [])
          description = Map.get(cmd, :description, "")

          # Left column: /name followed by optional argument hint
          left =
            if hint do
              "/#{name} #{hint}"
            else
              "/#{name}"
            end

          # Description optionally includes alias info
          right =
            case aliases do
              [] ->
                description

              alias_list ->
                alias_str = Enum.map_join(alias_list, ", ", &"/#{&1}")
                "#{description} (also: #{alias_str})"
            end

          {left, right}
        end)

      # Determine column width from longest left entry
      max_left = Enum.reduce(rows, 0, fn {left, _}, acc -> max(acc, String.length(left)) end)

      header = "Available commands:\n"

      body =
        Enum.map_join(rows, "\n", fn {left, right} ->
          padding = String.duplicate(" ", max_left - String.length(left) + 2)
          "  #{left}#{padding}#{right}"
        end)

      header <> body
    end
  end

  @doc """
  Build default command metadata for all built-in commands.

  Returns a list of maps that can be passed directly to `run/1`.
  This is the canonical registry of all slash commands. Commands that are
  only enabled conditionally (e.g., version requires USER_TYPE=ant) are
  listed here but callers should filter by their `enabled?/0` gate.
  """
  @spec default_commands() :: [map()]
  def default_commands do
    [
      %{name: "doctor", description: "Diagnose and verify your Claude Code installation"},
      %{name: "status", description: "Show Claude Code status"},
      %{name: "statusline", description: "Set up Claude Code's status line UI"},
      %{name: "version", description: "Print the current version"},
      %{name: "help", description: "Show this help"},
      %{name: "init", description: "Initialize a new CLAUDE.md for this repository"},
      %{name: "login", description: "Sign in with your Anthropic account"},
      %{name: "logout", description: "Sign out from your Anthropic account"},
      %{name: "add-dir", description: "Add a new working directory", argument_hint: "<path>"},
      %{name: "advisor", description: "Configure the advisor model", argument_hint: "[<model>|off]"},
      %{name: "context", description: "Visualize current context usage"},
      %{name: "copy", description: "Copy Claude's last response to clipboard", argument_hint: "[N]"},
      %{name: "exit", description: "Exit the REPL", aliases: ["quit"]},
      %{name: "files", description: "List all files currently in context"},
      %{name: "memory", description: "Edit Claude memory files"},
      %{name: "release-notes", description: "View release notes"},
      %{name: "stickers", description: "Order Claude Code stickers"},
      %{name: "feedback", description: "Submit feedback about Claude Code", aliases: ["bug"]},
      %{name: "upgrade", description: "Upgrade to Max for higher rate limits"}
    ]
  end
end
