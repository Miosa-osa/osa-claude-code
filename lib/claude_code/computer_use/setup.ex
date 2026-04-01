defmodule ClaudeCode.ComputerUse.Setup do
  @moduledoc """
  Computer-use MCP setup — registers computer use tools as MCP tools.

  Builds the dynamic MCP server config and the list of allowed tool names
  that bypass the normal per-tool permission prompt. The `computer-use` MCP
  server's `request_access` tool handles session-level approval instead.

  ## Why MCP?

  The API backend detects `mcp__computer-use__*` tool names and injects
  a computer-use availability hint into the system prompt. Built-in tools
  with different names would not trigger this hint. Both Claude Code and
  the Cowork desktop app use the same naming convention for this reason.

  ## Allowed tools

  All `mcp__computer-use__*` tool names are added to the `allowed_tools`
  list, bypassing per-invocation permission prompts. The `request_access`
  tool in the computer-use MCP package handles approval for the whole session.

  ## MCP server config

  The server config tells the MCP layer to run the computer-use server. In
  Elixir, the in-process MCP server is registered by name and intercepts
  calls without spawning a subprocess.
  """

  alias ClaudeCode.ComputerUse.Gates

  @server_name "computer-use"

  # Tool names exposed by the computer-use MCP package, mirroring
  # the TypeScript `buildComputerUseTools` output.
  @tool_names ~w[
    screenshot
    key
    type
    mouse_move
    left_click
    left_click_drag
    right_click
    middle_click
    double_click
    cursor_position
    get_screen_info
    scroll
    wait
    get_cursor_position
    request_access
    list_granted_applications
    get_frontmost_app
    open_app
  ]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Build the MCP config map and list of pre-approved tool names.

  Returns `%{mcp_config: map(), allowed_tools: [String.t()]}`.

  `mcp_config` maps the server name to its config (type, command, scope).
  `allowed_tools` contains the full `mcp__computer-use__<name>` tool names.
  """
  @spec setup_computer_use_mcp() :: %{
          mcp_config: map(),
          allowed_tools: list(String.t())
        }
  def setup_computer_use_mcp do
    coordinate_mode = Gates.coordinate_mode()

    # Build the tool name list. In the TypeScript source this calls
    # `buildComputerUseTools(capabilities, coordinate_mode)` which returns
    # tool descriptors; we map to tool names here. The coordinate_mode
    # affects which tools are included (e.g. normalized vs pixel tools).
    tool_names =
      case coordinate_mode do
        :normalized -> Enum.reject(@tool_names, &String.contains?(&1, "_px"))
        :pixels -> @tool_names
      end

    allowed_tools =
      Enum.map(tool_names, fn name -> "mcp__#{@server_name}__#{name}" end)

    mcp_config = %{
      @server_name => %{
        type: "stdio",
        # The command/args are never actually spawned — the MCP layer
        # intercepts by server name and routes to the in-process Elixir
        # GenServer. This config just needs to exist with type "stdio"
        # to hit the right branch in the MCP client.
        command: System.find_executable("claude_code") || "claude_code",
        args: ["--computer-use-mcp"],
        scope: "dynamic"
      }
    }

    %{mcp_config: mcp_config, allowed_tools: allowed_tools}
  end

  @doc "Return the MCP server name for computer use."
  @spec server_name() :: String.t()
  def server_name, do: @server_name

  @doc "Return true if the given MCP server name is the computer-use server."
  @spec computer_use_server?(String.t()) :: boolean()
  def computer_use_server?(name) do
    normalized = name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "-")
    normalized == @server_name
  end

  @doc """
  Return true if `tool_name` is a computer-use MCP tool name.
  """
  @spec computer_use_tool?(String.t()) :: boolean()
  def computer_use_tool?(tool_name) do
    String.starts_with?(tool_name, "mcp__#{@server_name}__")
  end
end
