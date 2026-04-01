defmodule ClaudeCode.Tools.ListMcpResources do
  @moduledoc """
  List resources from all connected MCP servers.

  Ported from: src/tools/ListMcpResourcesTool/ListMcpResourcesTool.ts

  Resources are static or dynamic data sources that MCP servers expose
  alongside their tools.  A resource has a URI, optional MIME type, and
  optional description.  Not all servers advertise resources; those that do
  not are silently skipped.

  ## Input

      %{"server" => "github"}   # optional — filter to a single server

  ## Output

  A JSON-encoded list of resource objects:

      [
        %{
          "uri"         => "github://repos/owner/repo",
          "name"        => "Repository metadata",
          "mimeType"    => "application/json",
          "description" => "...",
          "server"      => "github"
        },
        ...
      ]

  When no resources are found (either no connected servers, or none expose
  resources) the model receives a descriptive empty-result message rather
  than an empty array.
  """

  use ClaudeCode.Tool

  require Logger

  @tool_name "ListMcpResources"
  @max_result_size_bytes 100_000

  # ---------------------------------------------------------------------------
  # ClaudeCode.Tool behaviour
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def name, do: @tool_name

  @impl ClaudeCode.Tool
  def description do
    "List resources from all connected MCP servers. " <>
      "Resources are data sources (files, configs, schemas, etc.) exposed by MCP servers. " <>
      "Optionally filter to a specific server."
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "server" => %{
          "type" => "string",
          "description" => "Optional server name to filter resources by"
        }
      },
      "required" => []
    }
  end

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: @max_result_size_bytes

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "list resources from connected MCP servers"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"server" => server}) when is_binary(server), do: server
  def to_auto_classifier_input(_params), do: ""

  @impl ClaudeCode.Tool
  def validate_input(%{"server" => server}, _context) when is_binary(server) and server != "" do
    :ok
  end

  def validate_input(%{"server" => ""}, _context) do
    {:error, "server must not be empty (omit the key entirely to list all servers)", 1}
  end

  def validate_input(_params, _context), do: :ok

  @impl ClaudeCode.Tool
  def execute(params, context) do
    target_server = Map.get(params, "server")
    mcp_clients = get_mcp_clients(context)

    clients_to_query =
      if target_server do
        filtered = Enum.filter(mcp_clients, fn c -> client_name(c) == target_server end)

        if Enum.empty?(filtered) do
          available = mcp_clients |> Enum.map(&client_name/1) |> Enum.join(", ")

          return_error =
            "Server \"#{target_server}\" not found. " <>
              if(available == "",
                do: "No MCP servers are connected.",
                else: "Available servers: #{available}"
              )

          return_error
        else
          filtered
        end
      else
        mcp_clients
      end

    case clients_to_query do
      error when is_binary(error) ->
        {:error, error}

      clients ->
        resources = fetch_all_resources(clients)
        {:ok, ClaudeCode.Tool.ok_result(resources)}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp get_mcp_clients(context) do
    context
    |> Map.get(:options, %{})
    |> Map.get(:mcp_clients, [])
  end

  defp client_name(client) when is_map(client) do
    client[:name] || client["name"] || ""
  end

  defp client_name(_), do: ""

  defp client_connected?(client) when is_map(client) do
    status = client[:status] || client["status"] || client[:type] || client["type"]
    status in [:connected, "connected"]
  end

  defp client_connected?(_), do: false

  defp fetch_all_resources(clients) do
    manager = ClaudeCode.MCP.Manager

    tasks =
      Enum.map(clients, fn client ->
        Task.async(fn ->
          if client_connected?(client) do
            fetch_resources_for_client(manager, client_name(client))
          else
            []
          end
        end)
      end)

    tasks
    |> Task.yield_many(10_000)
    |> Enum.flat_map(fn
      {_task, {:ok, resources}} -> resources
      {_task, {:exit, reason}} ->
        Logger.warning("[ListMcpResources] Task failed: #{inspect(reason)}")
        []
      {_task, nil} ->
        []
    end)
  end

  defp fetch_resources_for_client(manager, server_name) do
    case ClaudeCode.MCP.Manager.list_all_resources(manager) do
      resources when is_list(resources) ->
        # Filter to resources belonging to this server (manager returns all).
        # Resources carry a :server key added during prefetch.
        Enum.filter(resources, fn r ->
          (r[:server] || r["server"]) == server_name
        end)
        |> Enum.map(&normalize_resource(&1, server_name))

      _ ->
        []
    end
  rescue
    err ->
      Logger.warning("[ListMcpResources] Failed to fetch resources for #{server_name}: #{inspect(err)}")
      []
  end

  defp normalize_resource(r, server_name) do
    %{
      "uri" => r[:uri] || r["uri"] || "",
      "name" => r[:name] || r["name"] || "",
      "mimeType" => r[:mimeType] || r[:mime_type] || r["mimeType"] || r["mime_type"],
      "description" => r[:description] || r["description"],
      "server" => server_name
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end
end
