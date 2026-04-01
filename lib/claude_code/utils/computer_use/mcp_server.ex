defmodule ClaudeCode.Utils.ComputerUse.McpServer do
  @moduledoc """
  In-process MCP server for the computer-use integration.

  Ported from: src/utils/computerUse/mcpServer.ts

  ## Responsibilities

    * `create_computer_use_mcp_server_for_cli/0` — builds the in-process
      server. Replaces the `list_tools` handler with one that includes
      installed-app names in the `request_access` description (a 1-second
      soft timeout governs app enumeration).

    * `run_computer_use_mcp_server/0` — subprocess entrypoint for
      `--computer-use-mcp`. Connects via stdio transport.

  ## App enumeration

  `try_get_installed_app_names/0` calls the executor's `list_installed_apps/0`
  with a 1-second soft timeout. If Spotlight is slow or the native module
  throws, the tool description omits the list — resolution happens at call
  time regardless; the model just doesn't get hints.
  """

  require Logger

  alias ClaudeCode.Utils.ComputerUse.AppNames
  alias ClaudeCode.Utils.ComputerUse.Gates
  alias ClaudeCode.Utils.ComputerUse.HostAdapter
  alias ClaudeCode.Utils.ComputerUse.Setup

  @app_enum_timeout_ms 1_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Build the in-process MCP server descriptor for the CLI.

  Returns a map with `:tools` (for `list_tools` responses) and
  `:handle_call` (the dispatch function for `call_tool` requests).

  Async — waits up to 1 second for app enumeration before returning.
  """
  @spec create_computer_use_mcp_server_for_cli() :: map()
  def create_computer_use_mcp_server_for_cli do
    adapter = HostAdapter.get()
    coord_mode = Gates.coordinate_mode()
    installed_app_names = try_get_installed_app_names(adapter)

    tools = build_tools(coord_mode, installed_app_names)

    %{
      list_tools: fn ->
        if adapter.is_disabled.() do
          []
        else
          tools
        end
      end,
      call_tool: fn name, args ->
        dispatch_tool(adapter, name, args)
      end,
      coordinate_mode: coord_mode,
      installed_app_names: installed_app_names
    }
  end

  @doc """
  Subprocess entrypoint for `--computer-use-mcp`.

  Connects the in-process server to stdio and exits cleanly when stdin closes.
  """
  @spec run_computer_use_mcp_server() :: :ok
  def run_computer_use_mcp_server do
    Logger.debug("[ComputerUse MCP] Starting MCP server")

    server = create_computer_use_mcp_server_for_cli()

    # Minimal stdio loop: read JSON-RPC from stdin, dispatch, write to stdout
    stdio_loop(server)

    Logger.debug("[ComputerUse MCP] MCP server stopped")
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp try_get_installed_app_names(adapter) do
    task = Task.async(fn ->
      try do
        case adapter do
          %{executor: executor} when is_map(executor) ->
            case Map.get(executor, :list_installed_apps) do
              nil -> nil
              fun when is_function(fun) -> fun.()
            end

          _ ->
            nil
        end
      rescue
        _ -> nil
      end
    end)

    case Task.yield(task, @app_enum_timeout_ms) do
      {:ok, result} when is_list(result) ->
        home = System.user_home()
        AppNames.filter_apps_for_description(result, home)

      _ ->
        Task.shutdown(task, :brutal_kill)

        Logger.debug(
          "[ComputerUse MCP] app enumeration exceeded #{@app_enum_timeout_ms}ms or failed; " <>
          "tool description omits list"
        )

        nil
    end
  end

  defp build_tools(coord_mode, installed_app_names) do
    %{setup_result: setup} = %{setup_result: Setup.setup_computer_use_mcp()}

    # Build tool descriptions incorporating the installed app names
    Enum.map(setup.allowed_tools, fn full_name ->
      short_name = full_name |> String.split("__") |> List.last()

      description =
        if short_name == "request_access" and is_list(installed_app_names) do
          "Request access to use computer tools.\n\nAvailable applications:\n" <>
            Enum.join(installed_app_names, "\n")
        else
          tool_description(short_name, coord_mode)
        end

      %{name: full_name, description: description}
    end)
  end

  defp tool_description("screenshot", _mode), do: "Take a screenshot of the screen"
  defp tool_description("mouse_move", :pixels), do: "Move the mouse to an absolute pixel position"
  defp tool_description("mouse_move", _), do: "Move the mouse to a normalized position (0.0-1.0)"
  defp tool_description("left_click", _), do: "Perform a left click"
  defp tool_description("right_click", _), do: "Perform a right click"
  defp tool_description("middle_click", _), do: "Perform a middle click"
  defp tool_description("double_click", _), do: "Perform a double click"
  defp tool_description("left_click_drag", _), do: "Click and drag"
  defp tool_description("scroll", _), do: "Scroll the mouse wheel"
  defp tool_description("key", _), do: "Press a keyboard key or combination"
  defp tool_description("type", _), do: "Type text"
  defp tool_description("cursor_position", _), do: "Get the current cursor position"
  defp tool_description("request_access", _), do: "Request access to use computer tools"
  defp tool_description("list_granted_applications", _), do: "List applications granted access"
  defp tool_description(name, _), do: "Computer use tool: #{name}"

  defp dispatch_tool(_adapter, _name, _args) do
    # Real dispatch goes through the executor. This stub satisfies the
    # server contract; the actual call routing happens in the MCP client.
    {:error, "dispatch not implemented in MCP server stub"}
  end

  defp stdio_loop(server) do
    # Minimal JSON-RPC stdio loop
    case IO.read(:line) do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      line ->
        handle_line(server, String.trim(line))
        stdio_loop(server)
    end
  end

  defp handle_line(server, line) when line != "" do
    case Jason.decode(line) do
      {:ok, request} ->
        response = handle_request(server, request)
        IO.puts(Jason.encode!(response))

      {:error, _} ->
        :ok
    end
  end

  defp handle_line(_server, _empty), do: :ok

  defp handle_request(server, %{"method" => "tools/list", "id" => id}) do
    tools = server.list_tools.()
    %{"jsonrpc" => "2.0", "id" => id, "result" => %{"tools" => tools}}
  end

  defp handle_request(server, %{"method" => "tools/call", "id" => id, "params" => params}) do
    name = params["name"]
    args = params["arguments"] || %{}

    case server.call_tool.(name, args) do
      {:ok, result} ->
        %{"jsonrpc" => "2.0", "id" => id, "result" => result}

      {:error, reason} ->
        %{
          "jsonrpc" => "2.0",
          "id" => id,
          "error" => %{"code" => -32_603, "message" => to_string(reason)}
        }
    end
  end

  defp handle_request(_server, %{"id" => id}) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32_601, "message" => "Method not found"}
    }
  end

  defp handle_request(_server, _notification), do: :ok
end
