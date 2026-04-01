defmodule ClaudeCode.Utils.ComputerUse.Common do
  @moduledoc """
  Shared constants and helpers for the computer-use MCP surface.

  Ported from: src/utils/computerUse/common.ts

  ## Constants

    * `computer_use_mcp_server_name/0` — the MCP server name (`"computer-use"`)
    * `cli_host_bundle_id/0`           — sentinel bundle ID for the CLI host
    * `cli_cu_capabilities/0`          — static capability map for macOS CLI
    * `terminal_bundle_id/0`           — bundle ID of the terminal we run inside

  ## Usage

  `is_computer_use_mcp_server?/1` checks whether an MCP server name
  normalises to `"computer-use"`.
  """

  # ---------------------------------------------------------------------------
  # Constants
  # ---------------------------------------------------------------------------

  @computer_use_mcp_server_name "computer-use"

  @doc "The MCP server name for the computer-use integration."
  @spec computer_use_mcp_server_name() :: String.t()
  def computer_use_mcp_server_name, do: @computer_use_mcp_server_name

  @doc """
  Sentinel bundle ID for the CLI host.

  Claude Code is a terminal app — it has no window. This never matches a real
  `NSWorkspace.frontmostApplication`, so the package's "host is frontmost"
  branch (mouse click-through exemption, keyboard safety-net) is dead code for
  us.
  """
  @spec cli_host_bundle_id() :: String.t()
  def cli_host_bundle_id, do: "com.anthropic.claude-code.cli-no-window"

  @doc """
  Static capability map for macOS CLI.

  `host_bundle_id` is NOT included here — it is added by the executor per
  `ComputerExecutor.capabilities`.
  """
  @spec cli_cu_capabilities() :: %{screenshot_filtering: atom(), platform: atom()}
  def cli_cu_capabilities do
    %{screenshot_filtering: :native, platform: :darwin}
  end

  # Fallback map from `$TERM` / terminal name to macOS bundle ID.
  # Covers the terminals we can distinguish; Linux entries are absent because
  # the CLI executor is macOS-only.
  @terminal_bundle_id_fallback %{
    "iTerm.app" => "com.googlecode.iterm2",
    "Apple_Terminal" => "com.apple.Terminal",
    "ghostty" => "com.mitchellh.ghostty",
    "kitty" => "net.kovidgoyal.kitty",
    "WarpTerminal" => "dev.warp.Warp-Stable",
    "vscode" => "com.microsoft.VSCode"
  }

  @doc """
  Bundle ID of the terminal emulator we're running inside.

  Checks `CF_BUNDLE_IDENTIFIER` env var first (set by LaunchServices when a
  `.app` bundle spawns a process). Falls back to a static lookup table keyed
  by `TERM_PROGRAM`. Returns `nil` when undetectable (SSH, cleared env,
  unknown terminal).
  """
  @spec terminal_bundle_id() :: String.t() | nil
  def terminal_bundle_id do
    System.get_env("__CFBundleIdentifier") ||
      Map.get(@terminal_bundle_id_fallback, System.get_env("TERM_PROGRAM") || "")
  end

  # ---------------------------------------------------------------------------
  # Helper
  # ---------------------------------------------------------------------------

  @doc """
  Check whether an MCP server name normalises to `"computer-use"`.
  """
  @spec is_computer_use_mcp_server?(String.t()) :: boolean()
  def is_computer_use_mcp_server?(name) do
    normalize_mcp_name(name) == @computer_use_mcp_server_name
  end

  # Normalise an MCP server name to lowercase with non-alphanumeric chars
  # replaced by hyphens (mirrors the TS normalizeNameForMCP helper).
  defp normalize_mcp_name(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end
end
