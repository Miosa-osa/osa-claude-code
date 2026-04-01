defmodule ClaudeCode.MCP.Protocol do
  @moduledoc """
  JSON-RPC 2.0 protocol implementation for the Model Context Protocol.

  Handles building requests, parsing responses, and encoding/decoding the
  newline-delimited JSON framing that stdio transports use.

  MCP uses JSON-RPC 2.0 with these methods:
    - initialize / notifications/initialized
    - tools/list, tools/call
    - resources/list, resources/read
    - prompts/list, prompts/get
    - roots/list (server -> client)
    - logging/setLevel, notifications/message
  """

  # JSON-RPC 2.0 error codes defined by the spec and MCP extensions.
  @parse_error -32_700
  @invalid_request -32_600
  @method_not_found -32_601
  @invalid_params -32_602
  @internal_error -32_603
  @connection_closed -32_000
  @request_timeout -32_001

  @type id :: pos_integer() | String.t()

  @type request :: %{
          jsonrpc: String.t(),
          id: id(),
          method: String.t(),
          params: map() | nil
        }

  @type notification :: %{
          jsonrpc: String.t(),
          method: String.t(),
          params: map() | nil
        }

  @type response :: %{
          jsonrpc: String.t(),
          id: id(),
          result: map() | nil,
          error: error_object() | nil
        }

  @type error_object :: %{
          code: integer(),
          message: String.t(),
          data: term() | nil
        }

  @type parsed_message ::
          {:request, id(), String.t(), map()}
          | {:notification, String.t(), map()}
          | {:response, id(), {:ok, map()} | {:error, error_object()}}

  @doc "Build a JSON-RPC 2.0 request map."
  @spec build_request(id(), String.t(), map() | nil) :: map()
  def build_request(id, method, params \\ nil) do
    msg = %{jsonrpc: "2.0", id: id, method: method}
    if params, do: Map.put(msg, :params, params), else: msg
  end

  @doc "Build a JSON-RPC 2.0 notification (no id, no response expected)."
  @spec build_notification(String.t(), map() | nil) :: map()
  def build_notification(method, params \\ nil) do
    msg = %{jsonrpc: "2.0", method: method}
    if params, do: Map.put(msg, :params, params), else: msg
  end

  @doc "Build a JSON-RPC 2.0 success response."
  @spec build_response(id(), map()) :: map()
  def build_response(id, result) do
    %{jsonrpc: "2.0", id: id, result: result}
  end

  @doc "Build a JSON-RPC 2.0 error response."
  @spec build_error_response(id(), integer(), String.t(), term()) :: map()
  def build_error_response(id, code, message, data \\ nil) do
    error = %{code: code, message: message}
    error = if data != nil, do: Map.put(error, :data, data), else: error
    %{jsonrpc: "2.0", id: id, error: error}
  end

  @doc """
  Encode a message to JSON and append a newline for newline-delimited framing.
  Used by stdio transport.
  """
  @spec encode(map()) :: {:ok, binary()} | {:error, term()}
  def encode(message) do
    case Jason.encode(message) do
      {:ok, json} -> {:ok, json <> "\n"}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Encode a message to JSON. Raises on failure.
  """
  @spec encode!(map()) :: binary()
  def encode!(message) do
    Jason.encode!(message) <> "\n"
  end

  @doc """
  Decode a single JSON-RPC message from a JSON string (without trailing newline).
  Returns a tagged tuple describing the message type.
  """
  @spec decode(String.t()) :: {:ok, parsed_message()} | {:error, term()}
  def decode(json) do
    case Jason.decode(json) do
      {:ok, msg} -> classify(msg)
      {:error, reason} -> {:error, {:parse_error, reason}}
    end
  end

  @doc """
  Classify a decoded JSON map into its message type.
  """
  @spec classify(map()) :: {:ok, parsed_message()} | {:error, term()}
  def classify(%{"jsonrpc" => "2.0"} = msg) do
    cond do
      # It is a request if it has both "id" and "method"
      has_key?(msg, "id") and has_key?(msg, "method") ->
        id = msg["id"]
        method = msg["method"]
        params = Map.get(msg, "params", %{})
        {:ok, {:request, id, method, params}}

      # It is a notification if it has "method" but no "id"
      has_key?(msg, "method") ->
        method = msg["method"]
        params = Map.get(msg, "params", %{})
        {:ok, {:notification, method, params}}

      # It is a response (success or error) if it has "id"
      has_key?(msg, "id") ->
        id = msg["id"]

        cond do
          has_key?(msg, "result") ->
            {:ok, {:response, id, {:ok, msg["result"]}}}

          has_key?(msg, "error") ->
            error = classify_error(msg["error"])
            {:ok, {:response, id, {:error, error}}}

          true ->
            {:error, {:invalid_message, "Response has id but neither result nor error"}}
        end

      true ->
        {:error, {:invalid_message, "Cannot classify JSON-RPC message"}}
    end
  end

  def classify(_other), do: {:error, {:invalid_message, "Missing jsonrpc field or wrong version"}}

  # ---- Standard initialize params ----------------------------------------

  @doc """
  Build the params map for the `initialize` request.
  Declares the client's capabilities to the server.
  """
  @spec initialize_params(keyword()) :: map()
  def initialize_params(opts \\ []) do
    client_name = Keyword.get(opts, :name, "claude-code-elixir")
    client_version = Keyword.get(opts, :version, "0.1.0")
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    %{
      protocolVersion: "2024-11-05",
      capabilities: %{
        roots: %{},
        # Declare elicitation support without sub-fields (some Java SDKs fail
        # on unknown properties if you declare {form: {}, url: {}}).
        elicitation: %{}
      },
      clientInfo: %{
        name: client_name,
        version: client_version,
        description: "Elixir port of Claude Code MCP client",
        roots: [%{uri: "file://#{cwd}"}]
      }
    }
  end

  # ---- Error code constants (publicly accessible) -------------------------

  def parse_error, do: @parse_error
  def invalid_request, do: @invalid_request
  def method_not_found, do: @method_not_found
  def invalid_params, do: @invalid_params
  def internal_error, do: @internal_error
  def connection_closed, do: @connection_closed
  def request_timeout, do: @request_timeout

  @doc "Return true if the error code indicates a closed/timed-out connection."
  @spec terminal_error?(integer()) :: boolean()
  def terminal_error?(code) when code in [@connection_closed, @request_timeout], do: true
  def terminal_error?(_), do: false

  # ---- Private helpers -----------------------------------------------------

  defp has_key?(map, key), do: Map.has_key?(map, key)

  defp classify_error(%{"code" => code, "message" => message} = err) do
    %{
      code: code,
      message: message,
      data: Map.get(err, "data")
    }
  end

  defp classify_error(other), do: %{code: @internal_error, message: inspect(other), data: nil}
end
