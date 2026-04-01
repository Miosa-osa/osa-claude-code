defmodule ClaudeCode.Utils.ComputerUse.Setup do
  @moduledoc """
  Build the dynamic MCP config and allowed-tool list for computer-use.

  Ported from: src/utils/computerUse/setup.ts

  ## Overview

  `setup_computer_use_mcp/0` returns:

    * `mcp_config` — a map describing the in-process MCP server. The command /
      args are never spawned; the client intercepts by server name and uses the
      in-process server. The config just needs to exist with `type: :stdio` to
      hit the right dispatch branch.
    * `allowed_tools` — the list of `mcp__computer-use__*` tool names that
      bypass the normal permission prompt. The `request_access` tool handles
      approval for the whole session.

  ## API backend hint

  The API backend detects `mcp__computer-use__*` tool names and emits a
  `COMPUTER_USE_MCP_AVAILABILITY_HINT` into the system prompt. Built-in tools
  with different names would not trigger it — this is why the MCP wrapper is
  necessary rather than using built-in tools directly.
  """

  alias ClaudeCode.Utils.ComputerUse.Common
  alias ClaudeCode.Utils.ComputerUse.Gates

  @type mcp_server_config :: %{
          type: :stdio,
          command: String.t(),
          args: [String.t()],
          scope: :dynamic
        }

  @type setup_result :: %{
          mcp_config: %{String.t() => mcp_server_config()},
          allowed_tools: [String.t()]
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Build and return the MCP config and allowed-tool list for computer-use.
  """
  @spec setup_computer_use_mcp() :: setup_result()
  def setup_computer_use_mcp do
    server_name = Common.computer_use_mcp_server_name()
    coord_mode = Gates.coordinate_mode()
    allowed_tools = build_allowed_tools(server_name, coord_mode)

    mcp_config = %{
      server_name => %{
        type: :stdio,
        command: System.find_executable("claude") || "claude",
        args: ["--computer-use-mcp"],
        scope: :dynamic
      }
    }

    %{mcp_config: mcp_config, allowed_tools: allowed_tools}
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  # Build the list of allowed tool names for the computer-use server.
  # Matches the TypeScript: buildComputerUseTools().map(t => buildMcpToolName(...))
  defp build_allowed_tools(server_name, coord_mode) do
    base_tools = base_computer_use_tools(coord_mode)

    Enum.map(base_tools, fn tool_name ->
      "mcp__#{server_name}__#{tool_name}"
    end)
  end

  # The set of computer-use tool names depends on the coordinate mode.
  # This mirrors the TypeScript `buildComputerUseTools` shape.
  defp base_computer_use_tools(_coord_mode) do
    [
      "screenshot",
      "mouse_move",
      "left_click",
      "right_click",
      "middle_click",
      "double_click",
      "left_click_drag",
      "scroll",
      "key",
      "type",
      "cursor_position",
      "request_access",
      "list_granted_applications"
    ]
  end
end
