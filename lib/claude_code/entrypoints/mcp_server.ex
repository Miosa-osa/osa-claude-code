defmodule ClaudeCode.Entrypoints.McpServer do
  @moduledoc """
  MCP (Model Context Protocol) server entrypoint for Claude Code.

  Ported from: src/entrypoints/mcp.ts

  Exposes the Claude Code tool-set as an MCP server so that external MCP
  clients (other AI assistants, editors, CI runners) can invoke Claude Code
  tools over the standard `stdio` MCP transport.

  ## Architecture

  ```
  MCP client (stdio)
       ↕  JSON-RPC 2.0
  McpServer  (this module)
       ↕
  Tool registry  →  individual tool handlers
  ```

  The server advertises exactly those tools that the active permission context
  allows.  Each tool call is dispatched through the normal `ClaudeCode.Tool`
  pipeline so permission checks, argument validation, and error formatting are
  consistent with the interactive CLI.

  ## Starting the server

      {:ok, _pid} = ClaudeCode.Entrypoints.McpServer.start_link(
        cwd: System.cwd!(),
        debug: false,
        verbose: false
      )

  ## Protocol details

  - `initialize` / `initialized` — standard MCP handshake
  - `tools/list` — returns the available tools with JSON Schema input schemas
  - `tools/call` — invokes a tool and returns result content blocks

  Tool output schemas follow the MCP `outputSchema` convention: when a tool
  declares an `:output_schema`, it is converted to JSON Schema and attached.
  Schemas with `anyOf`/`oneOf` at the root (e.g. from `z.union`) are omitted
  because the MCP SDK requires `type: "object"` at the root level.
  """

  use GenServer

  require Logger

  @server_name "claude/tengu"

  # ── Child spec / supervision ──────────────────────────────────────────────────

  @doc "Child spec for use in a supervision tree."
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :transient
    }
  end

  # ── Client API ────────────────────────────────────────────────────────────────

  @doc """
  Start the MCP server.

  Options:
  - `:cwd` — working directory for tool execution (required).
  - `:debug` — enable debug logging (default `false`).
  - `:verbose` — enable verbose output (default `false`).
  - `:version` — server version string (default `"0.0.0"`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Handle an incoming MCP JSON-RPC message.

  Parses the message, dispatches it, and returns the JSON-encoded response.
  """
  @spec handle_message(pid() | atom(), map()) :: {:ok, map() | nil} | {:error, map()}
  def handle_message(server \\ __MODULE__, message) do
    GenServer.call(server, {:handle_message, message}, :infinity)
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    debug = Keyword.get(opts, :debug, false)
    verbose = Keyword.get(opts, :verbose, false)
    version = Keyword.get(opts, :version, "0.0.0")

    Logger.debug("[McpServer] starting — cwd=#{cwd} debug=#{debug} verbose=#{verbose}")

    state = %{
      cwd: cwd,
      debug: debug,
      verbose: verbose,
      version: version,
      initialized: false,
      client_info: nil
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:handle_message, message}, _from, state) do
    {response, new_state} = dispatch(message, state)
    {:reply, response, new_state}
  end

  # ── MCP protocol dispatch ─────────────────────────────────────────────────────

  defp dispatch(%{"method" => "initialize", "id" => id, "params" => params}, state) do
    client_info = Map.get(params, "clientInfo", %{})
    Logger.debug("[McpServer] initialize — client=#{inspect(client_info)}")

    response = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => %{
        "protocolVersion" => "2024-11-05",
        "serverInfo" => %{
          "name" => @server_name,
          "version" => state.version
        },
        "capabilities" => %{"tools" => %{}}
      }
    }

    new_state = %{state | initialized: true, client_info: client_info}
    {{:ok, response}, new_state}
  end

  defp dispatch(%{"method" => "notifications/initialized"}, state) do
    Logger.debug("[McpServer] client initialized")
    {{:ok, nil}, state}
  end

  defp dispatch(%{"method" => "tools/list", "id" => id}, state) do
    tools = list_tools(state)

    response = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => %{"tools" => tools}
    }

    {{:ok, response}, state}
  end

  defp dispatch(%{"method" => "tools/call", "id" => id, "params" => params}, state) do
    tool_name = Map.get(params, "name")
    tool_input = Map.get(params, "arguments", %{})

    result = invoke_tool(tool_name, tool_input, state)

    response = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => %{
        "content" => result_to_content(result),
        "isError" => match?({:error, _}, result)
      }
    }

    {{:ok, response}, state}
  end

  defp dispatch(%{"method" => method, "id" => id}, state) do
    Logger.warning("[McpServer] unknown method: #{method}")

    response = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{
        "code" => -32_601,
        "message" => "Method not found: #{method}"
      }
    }

    {{:error, response}, state}
  end

  defp dispatch(%{"method" => method}, state) do
    # Notification (no id) — no response required.
    Logger.debug("[McpServer] notification: #{method}")
    {{:ok, nil}, state}
  end

  defp dispatch(msg, state) do
    Logger.warning("[McpServer] unrecognised message: #{inspect(msg)}")
    {{:ok, nil}, state}
  end

  # ── Tool listing ──────────────────────────────────────────────────────────────

  defp list_tools(state) do
    permission_ctx = build_permission_context(state)

    tool_list =
      if function_exported?(ClaudeCode.ToolRegistry, :list_tools, 1) do
        ClaudeCode.ToolRegistry.list_tools(permission_ctx)
      else
        []
      end

    Enum.map(tool_list, &tool_to_mcp_descriptor/1)
  end

  defp tool_to_mcp_descriptor(tool) do
    base = %{
      "name" => tool.name,
      "description" => Map.get(tool, :description, ""),
      "inputSchema" => tool_input_schema(tool)
    }

    case tool_output_schema(tool) do
      nil -> base
      schema -> Map.put(base, "outputSchema", schema)
    end
  end

  defp tool_input_schema(tool) do
    case Map.get(tool, :input_schema) do
      nil ->
        %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

      schema when is_map(schema) ->
        schema
    end
  end

  # Only attach outputSchema when it is a root-level object (MCP requirement).
  defp tool_output_schema(tool) do
    case Map.get(tool, :output_schema) do
      nil ->
        nil

      schema when is_map(schema) ->
        if Map.get(schema, "type") == "object" and
             not Map.has_key?(schema, "anyOf") and
             not Map.has_key?(schema, "oneOf"),
           do: schema,
           else: nil

      _ ->
        nil
    end
  end

  # ── Tool invocation ───────────────────────────────────────────────────────────

  defp invoke_tool(tool_name, tool_input, state) do
    permission_ctx = build_permission_context(state)

    find_fn =
      if function_exported?(ClaudeCode.ToolRegistry, :find_tool, 2),
        do: &ClaudeCode.ToolRegistry.find_tool/2,
        else: fn _name, _ctx -> {:error, :not_found} end

    case find_fn.(tool_name, permission_ctx) do
      {:ok, tool} ->
        tool.run.(tool_input, permission_ctx)

      {:error, :not_found} ->
        {:error, "Tool not found: #{tool_name}"}
    end
  rescue
    e ->
      Logger.error("[McpServer] tool #{tool_name} raised: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  # ── Helpers ───────────────────────────────────────────────────────────────────

  defp build_permission_context(state) do
    %{
      cwd: state.cwd,
      verbose: state.verbose,
      debug: state.debug,
      source: :mcp
    }
  end

  defp result_to_content({:ok, content}) when is_list(content), do: content

  defp result_to_content({:ok, text}) when is_binary(text) do
    [%{"type" => "text", "text" => text}]
  end

  defp result_to_content({:ok, other}) do
    [%{"type" => "text", "text" => inspect(other)}]
  end

  defp result_to_content({:error, message}) when is_binary(message) do
    [%{"type" => "text", "text" => message}]
  end

  defp result_to_content({:error, other}) do
    [%{"type" => "text", "text" => inspect(other)}]
  end
end
