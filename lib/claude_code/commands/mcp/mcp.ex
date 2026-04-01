defmodule ClaudeCode.Commands.MCP do
  @moduledoc """
  /mcp command — manage MCP server connections.

  Ported from: src/commands/mcp/mcp.tsx and src/commands/mcp/addCommand.ts

  ## Sub-commands

    /mcp                       Show MCP settings menu
    /mcp enable  [name|all]    Enable a server (or all disabled servers)
    /mcp disable [name|all]    Disable a server (or all enabled servers)
    /mcp reconnect <name>      Force-reconnect a specific server
    /mcp add <name> <cmd>      Add a new stdio MCP server (CLI path)
    /mcp add --transport sse   Add an SSE server
    /mcp add --transport http  Add an HTTP server

  ## Add sub-command

  `add/2` mirrors the Commander-based `mcp add` CLI from addCommand.ts.
  It validates the transport type, warns when a URL is given for stdio,
  and persists the config to the chosen scope (`local` | `user` | `project`).

  ## Enable/Disable

  Filters the live MCP client list from AppState, toggles connection status
  via `ClaudeCode.MCP.Manager`, and returns a summary string.
  """

  require Logger

  alias ClaudeCode.MCP.Config, as: MCPConfig
  alias ClaudeCode.MCP.Manager, as: MCPManager
  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.State.Store

  # Transport types recognised by the add sub-command.
  @valid_transports ["stdio", "sse", "http"]

  # Config scopes recognised by the add sub-command.
  @valid_scopes ["local", "user", "project"]

  # ── Types ─────────────────────────────────────────────────────────────────

  @type mcp_action ::
          :menu
          | {:enable, String.t()}
          | {:disable, String.t()}
          | {:reconnect, String.t()}
          | {:add, add_opts()}

  @type add_opts :: %{
          name: String.t(),
          command_or_url: String.t(),
          args: [String.t()],
          transport: String.t(),
          scope: String.t(),
          env: %{String.t() => String.t()},
          headers: %{String.t() => String.t()} | nil,
          client_id: String.t() | nil,
          callback_port: non_neg_integer() | nil
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Dispatch the /mcp command with optional args string.

  Returns `{:ok, message}` for text outcomes, or `{:ok, :menu}` when the
  settings menu should be rendered.
  """
  @spec call(String.t() | nil) :: {:ok, :menu | String.t()} | {:error, String.t()}
  def call(args \\ nil) do
    case parse_args(args) do
      :menu ->
        {:ok, :menu}

      {:enable, target} ->
        toggle_servers(:enable, target)

      {:disable, target} ->
        toggle_servers(:disable, target)

      {:reconnect, server_name} ->
        reconnect_server(server_name)
    end
  end

  @doc """
  Add a new MCP server to the given scope.

  `opts` follows the `add_opts()` type. `transport` defaults to `"stdio"`.
  """
  @spec add(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def add(name, command_or_url, opts \\ []) do
    transport = Keyword.get(opts, :transport, "stdio")
    scope = Keyword.get(opts, :scope, "local")
    args = Keyword.get(opts, :args, [])
    env = Keyword.get(opts, :env, %{})
    headers = Keyword.get(opts, :headers)
    client_id = Keyword.get(opts, :client_id)
    callback_port = Keyword.get(opts, :callback_port)

    with :ok <- validate_scope(scope),
         :ok <- validate_transport(transport),
         :ok <- validate_add_args(transport, command_or_url) do
      looks_like_url = url_like?(command_or_url)

      Analytics.log_event("tengu_mcp_add", %{
        type: transport,
        scope: scope,
        source: "command",
        transport: transport,
        transport_explicit: Keyword.has_key?(opts, :transport),
        looks_like_url: looks_like_url
      })

      server_config = build_server_config(transport, command_or_url, args, env, headers, client_id, callback_port)

      case MCPConfig.add_mcp_config(name, server_config, scope) do
        :ok ->
          summary = format_add_summary(transport, name, command_or_url, headers)
          {:ok, summary}

        {:error, reason} ->
          {:error, "Failed to add server: #{inspect(reason)}"}
      end
    end
  end

  # ── Private: parsing ──────────────────────────────────────────────────────

  defp parse_args(nil), do: :menu
  defp parse_args(""), do: :menu

  defp parse_args(args) do
    parts = args |> String.trim() |> String.split(~r/\s+/, trim: true)

    case parts do
      ["enable" | rest] ->
        target = if rest == [], do: "all", else: Enum.join(rest, " ")
        {:enable, target}

      ["disable" | rest] ->
        target = if rest == [], do: "all", else: Enum.join(rest, " ")
        {:disable, target}

      ["reconnect" | rest] when rest != [] ->
        {:reconnect, Enum.join(rest, " ")}

      _ ->
        :menu
    end
  end

  # ── Private: enable/disable ───────────────────────────────────────────────

  defp toggle_servers(action, target) do
    app_state = Store.get()
    # Exclude the ide client (internal, not user-facing).
    clients = Enum.reject(app_state.mcp.clients, &(&1[:name] == "ide"))
    is_enabling = action == :enable

    to_toggle =
      if target == "all" do
        Enum.filter(clients, fn c ->
          if is_enabling, do: c[:type] == "disabled", else: c[:type] != "disabled"
        end)
      else
        Enum.filter(clients, &(&1[:name] == target))
      end

    if to_toggle == [] do
      msg =
        if target == "all" do
          "All MCP servers are already #{if is_enabling, do: "enabled", else: "disabled"}"
        else
          "MCP server \"#{target}\" not found"
        end

      {:ok, msg}
    else
      for server <- to_toggle do
        MCPManager.toggle_enabled(server.name)
      end

      count = length(to_toggle)
      verb = if is_enabling, do: "Enabled", else: "Disabled"

      msg =
        if target == "all" do
          "#{verb} #{count} MCP server(s)"
        else
          "MCP server \"#{target}\" #{if is_enabling, do: "enabled", else: "disabled"}"
        end

      {:ok, msg}
    end
  end

  defp reconnect_server(server_name) do
    case MCPManager.reconnect(server_name) do
      :ok -> {:ok, "Reconnecting MCP server \"#{server_name}\"…"}
      {:error, :not_found} -> {:error, "MCP server \"#{server_name}\" not found"}
      {:error, reason} -> {:error, "Failed to reconnect: #{inspect(reason)}"}
    end
  end

  # ── Private: add helpers ──────────────────────────────────────────────────

  defp validate_scope(scope) when scope in @valid_scopes, do: :ok

  defp validate_scope(scope) do
    {:error, "Invalid scope \"#{scope}\". Must be one of: #{Enum.join(@valid_scopes, ", ")}"}
  end

  defp validate_transport(transport) when transport in @valid_transports, do: :ok

  defp validate_transport(transport) do
    {:error, "Invalid transport \"#{transport}\". Must be one of: #{Enum.join(@valid_transports, ", ")}"}
  end

  defp validate_add_args(transport, command_or_url) when transport in ["sse", "http"] do
    if command_or_url == "" or is_nil(command_or_url) do
      {:error, "URL is required for #{transport} transport."}
    else
      :ok
    end
  end

  defp validate_add_args(_transport, command_or_url) do
    if command_or_url == "" or is_nil(command_or_url) do
      {:error, "Command is required for stdio transport."}
    else
      :ok
    end
  end

  defp url_like?(value) do
    String.starts_with?(value, "http://") or
      String.starts_with?(value, "https://") or
      String.starts_with?(value, "localhost") or
      String.ends_with?(value, "/sse") or
      String.ends_with?(value, "/mcp")
  end

  defp build_server_config("sse", url, _args, _env, headers, client_id, callback_port) do
    base = %{type: "sse", url: url}
    base = if headers, do: Map.put(base, :headers, headers), else: base
    oauth = build_oauth(client_id, callback_port)
    if oauth, do: Map.put(base, :oauth, oauth), else: base
  end

  defp build_server_config("http", url, _args, _env, headers, client_id, callback_port) do
    base = %{type: "http", url: url}
    base = if headers, do: Map.put(base, :headers, headers), else: base
    oauth = build_oauth(client_id, callback_port)
    if oauth, do: Map.put(base, :oauth, oauth), else: base
  end

  defp build_server_config("stdio", command, args, env, _headers, _client_id, _callback_port) do
    base = %{type: "stdio", command: command, args: args}
    if env == %{}, do: base, else: Map.put(base, :env, env)
  end

  defp build_oauth(nil, nil), do: nil

  defp build_oauth(client_id, callback_port) do
    base = %{}
    base = if client_id, do: Map.put(base, :client_id, client_id), else: base
    base = if callback_port, do: Map.put(base, :callback_port, callback_port), else: base
    if base == %{}, do: nil, else: base
  end

  defp format_add_summary("sse", name, url, headers) do
    base = "Added SSE MCP server #{name} with URL: #{url} to scope config"
    if headers && map_size(headers) > 0, do: base <> "\nHeaders: #{inspect(headers)}", else: base
  end

  defp format_add_summary("http", name, url, headers) do
    base = "Added HTTP MCP server #{name} with URL: #{url} to scope config"
    if headers && map_size(headers) > 0, do: base <> "\nHeaders: #{inspect(headers)}", else: base
  end

  defp format_add_summary("stdio", name, command, _headers) do
    "Added stdio MCP server #{name} with command: #{command}"
  end
end
