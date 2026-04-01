defmodule ClaudeCode.Entrypoints do
  @moduledoc """
  Public entrypoint surface for Claude Code.

  Ported from: src/entrypoints/ (directory)

  This module re-exports the key types and functions from the entrypoints
  sub-modules, providing a single import point for consumers of the SDK.

  ## Sub-modules

  | Module | Ported from | Purpose |
  |--------|-------------|---------|
  | `ClaudeCode.Entrypoints.Init` | `init.ts` | Startup sequence |
  | `ClaudeCode.Entrypoints.McpServer` | `mcp.ts` | MCP server entrypoint |
  | `ClaudeCode.Entrypoints.SandboxTypes` | `sandboxTypes.ts` | Sandbox config types |
  | `ClaudeCode.Entrypoints.SDK.CoreTypes` | `sdk/coreTypes.ts` | Serialisable SDK types |
  | `ClaudeCode.Entrypoints.SDK.ControlSchemas` | `sdk/controlSchemas.ts` | Control protocol schemas |
  | `ClaudeCode.Entrypoints.SDK.AgentSdkTypes` | `agentSdkTypes.ts` | Runtime SDK types |

  ## Quick start

      # Initialise the application (idempotent):
      :ok = ClaudeCode.Entrypoints.init()

      # Start the MCP server:
      {:ok, _pid} = ClaudeCode.Entrypoints.start_mcp_server(cwd: File.cwd!())

      # Parse a control protocol message:
      {:ok, msg} = ClaudeCode.Entrypoints.parse_control_request(%{"subtype" => "interrupt"})
  """

  alias ClaudeCode.Entrypoints.Init
  alias ClaudeCode.Entrypoints.McpServer
  alias ClaudeCode.Entrypoints.SDK.ControlSchemas

  # ── Delegated init ─────────────────────────────────────────────────────────────

  @doc """
  Run the full application initialisation sequence.

  Delegates to `ClaudeCode.Entrypoints.Init.run/1`. Idempotent.
  """
  @spec init(keyword()) :: :ok | {:error, term()}
  defdelegate init(opts \\ []), to: Init, as: :run

  @doc "Returns `true` when `init/1` has completed successfully."
  @spec initialized?() :: boolean()
  defdelegate initialized?(), to: Init

  # ── MCP server ─────────────────────────────────────────────────────────────────

  @doc """
  Start the MCP server GenServer.

  Options: `:cwd`, `:debug`, `:verbose`, `:version`.
  """
  @spec start_mcp_server(keyword()) :: GenServer.on_start()
  defdelegate start_mcp_server(opts), to: McpServer, as: :start_link

  @doc """
  Dispatch a JSON-decoded MCP request map through the server.

  Returns `{:ok, response_map | nil}` or `{:error, error_map}`.
  """
  @spec handle_mcp_message(map()) :: {:ok, map() | nil} | {:error, map()}
  defdelegate handle_mcp_message(message), to: McpServer, as: :handle_message

  # ── Control protocol ───────────────────────────────────────────────────────────

  @doc """
  Parse an SDK control-request map.

  Accepts JSON-decoded (string-keyed) or atom-keyed maps.
  Returns `{:ok, request}` or `{:error, reason}`.
  """
  @spec parse_control_request(map()) ::
          {:ok, ControlSchemas.sdk_control_request()} | {:error, String.t()}
  defdelegate parse_control_request(raw), to: ControlSchemas, as: :parse_request
end
