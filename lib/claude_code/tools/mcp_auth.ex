defmodule ClaudeCode.Tools.McpAuthTool do
  @moduledoc """
  Trigger OAuth authentication for an MCP server that requires it.

  Ported from: src/tools/McpAuthTool/McpAuthTool.ts

  This is a pseudo-tool surfaced in place of a server's real tools when the
  server is installed but unauthenticated (HTTP 401 / needs_auth status).  The
  model calls it to initiate the OAuth flow; the tool returns the authorization
  URL for the user to open in their browser.

  Once the user completes authorization, `ClaudeCode.MCP.Manager` reconnects
  the server and makes its real tools available, automatically replacing this
  pseudo-tool (the name prefix `mcp__<server>__` is shared, so the registry
  wipes this entry and inserts the real ones).

  ## Transport support

  OAuth is only supported for `:sse` and `:http` transports.  Calling this
  tool on a `:stdio` or `:claudeai_proxy` server returns a `status: "unsupported"`
  response with guidance for the user.

  ## Result shape

      %{
        status: "auth_url" | "unsupported" | "error",
        message: String.t(),
        auth_url: String.t() | nil
      }
  """

  use ClaudeCode.Tool

  require Logger

  alias ClaudeCode.MCP.Auth

  @max_result_size_bytes 10_000

  # ---------------------------------------------------------------------------
  # Struct — one instance per unauthenticated server
  # ---------------------------------------------------------------------------

  @typedoc """
  Runtime descriptor for an MCP auth pseudo-tool.

  - `:server_name` — logical server name (e.g. `"linear"`)
  - `:server_config` — the full server config map from `ClaudeCode.MCP.Config`
  - `:manager` — MCP.Manager reference (default: `ClaudeCode.MCP.Manager`)
  """
  @type t :: %__MODULE__{
          server_name: String.t(),
          server_config: map(),
          manager: GenServer.server()
        }

  defstruct [
    :server_name,
    :server_config,
    manager: ClaudeCode.MCP.Manager
  ]

  # ---------------------------------------------------------------------------
  # Factory
  # ---------------------------------------------------------------------------

  @doc """
  Build an `McpAuthTool` struct for the given server.

  `server_config` should be the config map for the server (as stored in the
  MCP manager), containing at minimum a `:type` key (`:stdio`, `:sse`, `:http`,
  or `:claudeai_proxy`).
  """
  @spec for_server(String.t(), map(), keyword()) :: t()
  def for_server(server_name, server_config, opts \\ []) do
    %__MODULE__{
      server_name: server_name,
      server_config: server_config,
      manager: Keyword.get(opts, :manager, ClaudeCode.MCP.Manager)
    }
  end

  # ---------------------------------------------------------------------------
  # Wire name helpers
  # ---------------------------------------------------------------------------

  @doc """
  The wire name for the auth pseudo-tool of `server_name`:
  `mcp__<server>__authenticate`.
  """
  @spec qualified_name(String.t()) :: String.t()
  def qualified_name(server_name), do: "mcp__#{server_name}__authenticate"

  @doc "User-facing display name."
  @spec user_facing_name(t()) :: String.t()
  def user_facing_name(%__MODULE__{server_name: s}), do: "#{s} - authenticate (MCP)"

  # ---------------------------------------------------------------------------
  # Description helpers
  # ---------------------------------------------------------------------------

  @doc "Build the dynamic description shown to the model for this pseudo-tool."
  @spec build_description(String.t(), map()) :: String.t()
  def build_description(server_name, server_config) do
    transport = server_config[:type] || server_config["type"] || :stdio
    url = server_config[:url] || server_config["url"]
    location = if url, do: "#{transport} at #{url}", else: to_string(transport)

    "The `#{server_name}` MCP server (#{location}) is installed but requires authentication. " <>
      "Call this tool to start the OAuth flow — you'll receive an authorization URL to share with the user. " <>
      "Once the user completes authorization in their browser, the server's real tools will become available automatically."
  end

  # ---------------------------------------------------------------------------
  # ClaudeCode.Tool behaviour callbacks (static placeholder)
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def name, do: "mcp__auth__authenticate"

  @impl ClaudeCode.Tool
  def description, do: "Authenticate an MCP server that requires OAuth."

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{},
      "required" => []
    }
  end

  @impl ClaudeCode.Tool
  def mcp?, do: true

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: @max_result_size_bytes

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: false

  @impl ClaudeCode.Tool
  def read_only?(_params), do: false

  @impl ClaudeCode.Tool
  def check_permissions(_params, _context), do: :allow

  @impl ClaudeCode.Tool
  def execute(_params, context) do
    case Map.get(context, :mcp_auth_tool) do
      %__MODULE__{} = auth_tool ->
        call_auth_tool(auth_tool, context)

      nil ->
        {:error, "McpAuthTool called without server routing context"}
    end
  end

  @doc """
  Perform the OAuth flow for the server described in `auth_tool`.

  The call blocks until the authorization URL is produced (or the flow
  completes silently via cached credentials).  Reconnection after the user
  approves in the browser happens asynchronously via the MCP manager.

  Returns `{:ok, tool_result()}` in all non-crash scenarios; the result
  payload's `status` field encodes success/failure details.
  """
  @spec call_auth_tool(t(), ClaudeCode.Tool.tool_use_context()) ::
          {:ok, ClaudeCode.Tool.tool_result()} | {:error, term()}
  def call_auth_tool(%__MODULE__{} = auth_tool, _context) do
    server_name = auth_tool.server_name
    config = auth_tool.server_config
    transport = config[:type] || config["type"] || :stdio

    cond do
      transport == :claudeai_proxy ->
        data = %{
          status: "unsupported",
          message:
            "This is a claude.ai MCP connector. Ask the user to run /mcp and select \"#{server_name}\" to authenticate."
        }

        {:ok, ClaudeCode.Tool.ok_result(data)}

      transport not in [:sse, :http, "sse", "http"] ->
        data = %{
          status: "unsupported",
          message:
            "Server \"#{server_name}\" uses #{transport} transport which does not support OAuth from this tool. " <>
              "Ask the user to run /mcp and authenticate manually."
        }

        {:ok, ClaudeCode.Tool.ok_result(data)}

      true ->
        perform_oauth_flow(server_name, config, auth_tool.manager)
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp perform_oauth_flow(server_name, config, manager) do
    url = config[:url] || config["url"]

    if is_nil(url) do
      data = %{
        status: "error",
        message: "Server \"#{server_name}\" has no URL configured — cannot start OAuth flow."
      }

      {:ok, ClaudeCode.Tool.ok_result(data)}
    else
      case start_oauth_and_get_auth_url(server_name, url, manager) do
        {:ok, auth_url} when is_binary(auth_url) ->
          data = %{
            status: "auth_url",
            auth_url: auth_url,
            message:
              "Ask the user to open this URL in their browser to authorize the #{server_name} MCP server:\n\n" <>
                "#{auth_url}\n\nOnce they complete the flow, the server's tools will become available automatically."
          }

          {:ok, ClaudeCode.Tool.ok_result(data)}

        {:ok, nil} ->
          data = %{
            status: "auth_url",
            message:
              "Authentication completed silently for #{server_name}. " <>
                "The server's tools should now be available."
          }

          {:ok, ClaudeCode.Tool.ok_result(data)}

        {:error, reason} ->
          data = %{
            status: "error",
            message:
              "Failed to start OAuth flow for #{server_name}: #{reason}. " <>
                "Ask the user to run /mcp and authenticate manually."
          }

          {:ok, ClaudeCode.Tool.ok_result(data)}
      end
    end
  end

  # Delegates to ClaudeCode.MCP.Auth if available, otherwise falls back to a
  # stub that tells the user to authenticate manually.  This keeps the tool
  # functional even when the auth subsystem has not been wired up yet.
  defp start_oauth_and_get_auth_url(server_name, url, manager) do
    if function_exported?(Auth, :start_oauth_flow, 3) do
      Auth.start_oauth_flow(server_name, url, manager: manager)
    else
      Logger.warning(
        "[McpAuthTool] ClaudeCode.MCP.Auth.start_oauth_flow/3 not available — " <>
          "returning unsupported for #{server_name}"
      )

      {:error,
       "OAuth client not configured. Ask the user to authenticate via /mcp and try again."}
    end
  end
end
