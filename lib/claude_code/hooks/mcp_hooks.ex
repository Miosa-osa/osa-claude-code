defmodule ClaudeCode.Hooks.McpHooks do
  @moduledoc """
  MCP (Model Context Protocol) client and connectivity hooks.

  Ports the following TypeScript hooks:
  - useMergedClients.ts — deduplicates MCP client lists (see also ToolHooks)
  - notifs/useMcpConnectivityStatus.tsx — notification when MCP servers fail to connect
  - notifs/useLspInitializationNotification.tsx — LSP server error notification
  - useIdeConnectionStatus.ts — IDE MCP connection status (see also IdeHooks)

  Note: The core client merging logic lives in `ClaudeCode.Hooks.ToolHooks.merge_clients/2`.
  This module focuses on MCP-level monitoring and status reporting.

  In Elixir:
  - MCP server connections are supervised by `ClaudeCode.MCP.Supervisor`
  - Server status is polled via `ClaudeCode.MCP.Manager`
  - Connectivity failures are broadcast via PubSub and turned into notifications
  - LSP servers are managed by `ClaudeCode.Services.Lsp.Manager`
  """

  require Logger

  @lsp_poll_interval_ms 5_000

  # ---------------------------------------------------------------------------
  # useMcpConnectivityStatus — MCP failure notifications
  # ---------------------------------------------------------------------------

  @doc """
  Checks the MCP client list for failed connections and returns notifications
  for any that have failed.

  Replaces: useMcpConnectivityStatus.tsx (effect body)
  """
  @spec check_mcp_connectivity(
          session_id :: String.t(),
          mcp_clients :: [map()]
        ) :: :ok
  def check_mcp_connectivity(session_id, mcp_clients) do
    if remote_mode?() do
      :ok
    else
      failed_local = Enum.filter(mcp_clients, &local_client_failed?/1)
      failed_claude_ai = Enum.filter(mcp_clients, &claude_ai_client_failed?/1)

      Enum.each(failed_local, fn client ->
        ClaudeCode.Hooks.NotificationHooks.add_notification(session_id, %{
          key: "mcp-failed-#{client.name}",
          text: "MCP server '#{client.name}' failed to connect",
          color: "error",
          priority: :high,
          timeout_ms: nil
        })
      end)

      if failed_claude_ai != [] and not claude_ai_mcp_ever_connected?() do
        ClaudeCode.Hooks.NotificationHooks.add_notification(session_id, %{
          key: "mcp-claude-ai-failed",
          text: "Claude.ai MCP integration failed to connect",
          color: "warning",
          priority: :medium,
          timeout_ms: nil
        })
      end

      :ok
    end
  end

  defp local_client_failed?(%{type: :failed, config: %{type: type}})
       when type not in [:claude_ai, :sse_claude_ai],
       do: true

  defp local_client_failed?(_), do: false

  defp claude_ai_client_failed?(%{type: :failed, config: %{type: type}})
       when type in [:claude_ai, :sse_claude_ai],
       do: true

  defp claude_ai_client_failed?(_), do: false

  defp claude_ai_mcp_ever_connected? do
    ClaudeCode.Services.MCP.ClaudeAi.ever_connected?()
  end

  # ---------------------------------------------------------------------------
  # useLspInitializationNotification — LSP error notifications
  # ---------------------------------------------------------------------------

  @doc """
  Schedules the next LSP status poll.

  Replaces: useInterval in useLspInitializationNotification.tsx
  """
  @spec schedule_lsp_poll() :: reference()
  def schedule_lsp_poll do
    Process.send_after(self(), :lsp_status_poll, @lsp_poll_interval_ms)
  end

  @doc """
  Polls LSP server initialization status and surfaces notifications for any errors.

  Returns the list of notifications added.

  Replaces: useLspInitializationNotification.tsx (poll body)
  """
  @spec check_lsp_status(session_id :: String.t()) :: [map()]
  def check_lsp_status(session_id) do
    if remote_mode?() or not lsp_enabled?() do
      []
    else
      init_status = ClaudeCode.Services.Lsp.Manager.get_initialization_status()
      servers = ClaudeCode.Services.Lsp.Manager.get_lsp_server_manager()

      errors = collect_lsp_errors(init_status, servers)

      Enum.map(errors, fn error ->
        notif = %{
          key: "lsp-error-#{error.server_id}",
          text: "LSP server error: #{error.message}",
          color: "error",
          priority: :high,
          timeout_ms: nil
        }

        ClaudeCode.Hooks.NotificationHooks.add_notification(session_id, notif)
        notif
      end)
    end
  end

  defp collect_lsp_errors(%{status: :failed, message: msg}, _) do
    [%{server_id: "manager", message: msg}]
  end

  defp collect_lsp_errors(_, servers) when is_map(servers) do
    servers
    |> Map.values()
    |> Enum.filter(&(&1[:status] == :error))
    |> Enum.map(&%{server_id: &1.id, message: &1[:error_message] || "Unknown LSP error"})
  end

  defp collect_lsp_errors(_, _), do: []

  # ---------------------------------------------------------------------------
  # useInboxPoller LSP plugin errors — store in app state
  # ---------------------------------------------------------------------------

  @doc """
  Updates the plugin errors list in AppState with any LSP server errors.
  This makes them visible in /doctor output.

  Replaces: setAppState plugins.errors path in useLspInitializationNotification.tsx
  """
  @spec update_plugin_errors(
          session_id :: String.t(),
          lsp_errors :: [map()]
        ) :: :ok
  def update_plugin_errors(session_id, lsp_errors) do
    ClaudeCode.State.Store.update_state(session_id, fn state ->
      existing_errors = get_in(state, [:plugins, :errors]) || []
      # Remove stale LSP errors, add fresh ones
      filtered = Enum.reject(existing_errors, &Map.get(&1, :source) == :lsp)
      fresh = Enum.map(lsp_errors, &Map.put(&1, :source, :lsp))

      put_in(state, [:plugins, :errors], filtered ++ fresh)
    end)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp remote_mode? do
    System.get_env("CLAUDE_CODE_REMOTE_MODE") in ["1", "true", "yes"]
  end

  defp lsp_enabled? do
    System.get_env("ENABLE_LSP_TOOL") in ["1", "true", "yes"]
  end
end
