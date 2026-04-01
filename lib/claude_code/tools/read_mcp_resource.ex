defmodule ClaudeCode.Tools.ReadMcpResource do
  @moduledoc """
  Read a specific resource by URI from a connected MCP server.

  Ported from: src/tools/ReadMcpResourceTool/ReadMcpResourceTool.ts

  ## Input

      %{
        "server" => "filesystem",  # required — logical server name
        "uri"    => "file:///home/user/doc.txt"  # required — resource URI
      }

  ## Output

  A JSON-encoded map with a `contents` list.  Each content item is:

      %{
        "uri"          => "file:///home/user/doc.txt",
        "mimeType"     => "text/plain",
        "text"         => "file contents..."     # for text resources
        # OR
        "blobSavedTo"  => "/tmp/mcp-resource-..." # for binary resources
        "text"         => "[Binary content saved...]"
      }

  ## Binary content handling

  MCP servers may return `blob` (base64-encoded binary) content.  When a blob
  is detected, it is decoded and persisted to a temporary file in the system
  temp directory.  The model receives the file path and a descriptive message
  rather than the raw base64 string — avoiding context pollution.
  """

  use ClaudeCode.Tool

  require Logger

  @tool_name "ReadMcpResource"
  @max_result_size_bytes 100_000

  # ---------------------------------------------------------------------------
  # ClaudeCode.Tool behaviour
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def name, do: @tool_name

  @impl ClaudeCode.Tool
  def description do
    "Read a specific resource by URI from a connected MCP server. " <>
      "Use ListMcpResources first to discover available resource URIs."
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "server" => %{
          "type" => "string",
          "description" => "The MCP server name"
        },
        "uri" => %{
          "type" => "string",
          "description" => "The resource URI to read"
        }
      },
      "required" => ["server", "uri"]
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
  def search_hint, do: "read a specific MCP resource by URI"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"server" => s, "uri" => u}), do: "#{s} #{u}"
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    server = Map.get(params, "server", "")
    uri = Map.get(params, "uri", "")

    cond do
      not is_binary(server) or String.trim(server) == "" ->
        {:error, "server is required and must be a non-empty string", 1}

      not is_binary(uri) or String.trim(uri) == "" ->
        {:error, "uri is required and must be a non-empty string", 2}

      true ->
        :ok
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    server_name = Map.fetch!(params, "server")
    uri = Map.fetch!(params, "uri")

    mcp_clients = get_mcp_clients(context)

    case find_client(mcp_clients, server_name) do
      nil ->
        available = mcp_clients |> Enum.map(&client_name/1) |> Enum.join(", ")

        msg =
          "Server \"#{server_name}\" not found. " <>
            if(available == "",
              do: "No MCP servers are connected.",
              else: "Available servers: #{available}"
            )

        {:error, msg}

      client when not is_map(client) ->
        {:error, "Server \"#{server_name}\" entry is malformed"}

      client ->
        status = client[:status] || client["status"] || client[:type] || client["type"]

        cond do
          status not in [:connected, "connected"] ->
            {:error, "Server \"#{server_name}\" is not connected"}

          not server_supports_resources?(client) ->
            {:error, "Server \"#{server_name}\" does not support resources"}

          true ->
            do_read_resource(server_name, uri, context)
        end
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

  defp client_name(c) when is_map(c), do: c[:name] || c["name"] || ""
  defp client_name(_), do: ""

  defp find_client(clients, name) do
    Enum.find(clients, fn c -> client_name(c) == name end)
  end

  defp server_supports_resources?(client) when is_map(client) do
    caps = client[:capabilities] || client["capabilities"] || %{}
    resources = caps[:resources] || caps["resources"]
    not is_nil(resources) and resources != false
  end

  defp server_supports_resources?(_), do: false

  defp do_read_resource(server_name, uri, _context) do
    manager = ClaudeCode.MCP.Manager

    case ClaudeCode.MCP.Manager.read_resource(manager, server_name, uri) do
      {:ok, %{"contents" => raw_contents}} when is_list(raw_contents) ->
        contents = Enum.with_index(raw_contents) |> Enum.map(&process_content_item(&1, server_name, uri))
        {:ok, ClaudeCode.Tool.ok_result(%{"contents" => contents})}

      {:ok, result} ->
        {:ok, ClaudeCode.Tool.ok_result(result)}

      {:error, reason} ->
        {:error, "Failed to read resource #{uri} from #{server_name}: #{inspect(reason)}"}
    end
  rescue
    UndefinedFunctionError ->
      # MCP.Manager.read_resource/3 may not exist in all builds — fall back
      # to a direct call via the manager's call_tool mechanism.
      fallback_read_resource(server_name, uri)
  end

  defp fallback_read_resource(server_name, uri) do
    Logger.debug("[ReadMcpResource] Using fallback read path for #{server_name}:#{uri}")

    case ClaudeCode.MCP.Manager.call_tool(
           ClaudeCode.MCP.Manager,
           "mcp__#{server_name}__resources/read",
           %{"uri" => uri}
         ) do
      {:ok, result} ->
        {:ok, ClaudeCode.Tool.ok_result(%{"contents" => [%{"uri" => uri, "text" => format_result(result)}]})}

      {:error, _} ->
        {:error,
         "Server \"#{server_name}\" does not support the resources/read protocol method. " <>
           "Use the server's own read tools instead."}
    end
  end

  defp format_result(r) when is_binary(r), do: r
  defp format_result(r), do: Jason.encode!(r)

  defp process_content_item({item, index}, server_name, resource_uri) do
    uri = item["uri"] || item[:uri] || resource_uri
    mime_type = item["mimeType"] || item[:mime_type] || item[:mimeType]

    cond do
      Map.has_key?(item, "text") or Map.has_key?(item, :text) ->
        result = %{"uri" => uri}
        result = if mime_type, do: Map.put(result, "mimeType", mime_type), else: result
        Map.put(result, "text", item["text"] || item[:text])

      Map.has_key?(item, "blob") or Map.has_key?(item, :blob) ->
        blob_b64 = item["blob"] || item[:blob]

        case decode_and_persist_blob(blob_b64, mime_type, index, server_name, uri) do
          {:ok, filepath, size} ->
            result = %{"uri" => uri}
            result = if mime_type, do: Map.put(result, "mimeType", mime_type), else: result

            result
            |> Map.put("blobSavedTo", filepath)
            |> Map.put(
              "text",
              blob_saved_message(filepath, mime_type, size, server_name, uri)
            )

          {:error, reason} ->
            result = %{"uri" => uri}
            result = if mime_type, do: Map.put(result, "mimeType", mime_type), else: result
            Map.put(result, "text", "Binary content could not be saved to disk: #{reason}")
        end

      true ->
        result = %{"uri" => uri}
        if mime_type, do: Map.put(result, "mimeType", mime_type), else: result
    end
  end

  defp decode_and_persist_blob(blob_b64, mime_type, index, _server_name, _uri)
       when is_binary(blob_b64) do
    case Base.decode64(blob_b64, padding: false) do
      {:ok, raw_bytes} ->
        ext = mime_to_extension(mime_type)
        persist_id = "mcp-resource-#{System.os_time(:millisecond)}-#{index}-#{random_hex(6)}"
        filename = "#{persist_id}#{ext}"
        filepath = Path.join(System.tmp_dir!(), filename)

        case File.write(filepath, raw_bytes) do
          :ok -> {:ok, filepath, byte_size(raw_bytes)}
          {:error, reason} -> {:error, "Failed to write to #{filepath}: #{reason}"}
        end

      :error ->
        {:error, "Failed to decode base64 blob content"}
    end
  end

  defp decode_and_persist_blob(_, _, _, _, _), do: {:error, "Blob content is not a string"}

  defp mime_to_extension(nil), do: ".bin"
  defp mime_to_extension("image/png"), do: ".png"
  defp mime_to_extension("image/jpeg"), do: ".jpg"
  defp mime_to_extension("image/gif"), do: ".gif"
  defp mime_to_extension("image/webp"), do: ".webp"
  defp mime_to_extension("image/svg+xml"), do: ".svg"
  defp mime_to_extension("application/pdf"), do: ".pdf"
  defp mime_to_extension("application/zip"), do: ".zip"
  defp mime_to_extension("audio/mpeg"), do: ".mp3"
  defp mime_to_extension("audio/wav"), do: ".wav"
  defp mime_to_extension("video/mp4"), do: ".mp4"
  defp mime_to_extension("text/plain"), do: ".txt"
  defp mime_to_extension("text/html"), do: ".html"
  defp mime_to_extension("application/json"), do: ".json"
  defp mime_to_extension(_), do: ".bin"

  defp blob_saved_message(filepath, mime_type, size, server_name, uri) do
    type_str = if mime_type, do: " (#{mime_type})", else: ""

    "[Resource from #{server_name} at #{uri}] " <>
      "Binary content#{type_str} saved to #{filepath} (#{format_bytes(size)})"
  end

  defp format_bytes(n) when n < 1024, do: "#{n} bytes"
  defp format_bytes(n) when n < 1024 * 1024, do: "#{Float.round(n / 1024, 1)} KB"
  defp format_bytes(n), do: "#{Float.round(n / (1024 * 1024), 1)} MB"

  defp random_hex(n) do
    :crypto.strong_rand_bytes(n) |> Base.encode16(case: :lower) |> binary_part(0, n)
  end
end
