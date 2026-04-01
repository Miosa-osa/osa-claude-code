defmodule ClaudeCode.Commands.Chrome do
  @moduledoc """
  /chrome command — manage Claude in Chrome integration.

  Ported from: src/commands/chrome/chrome.tsx

  ## Claude in Chrome

  Claude in Chrome is a browser extension that lets Claude Code control the
  Chrome browser: navigate sites, fill forms, capture screenshots, record
  GIFs, and access console logs and network requests.

  The Chrome MCP server (`CLAUDE_IN_CHROME_MCP_SERVER_NAME`) handles the
  actual communication. This command manages the integration settings.

  ## Actions

    - `:install_extension`  — open the Chrome Web Store page for the extension.
    - `:manage_permissions` — open the Claude.ai Chrome permissions page.
    - `:reconnect`          — re-open the reconnect URL and re-check extension status.
    - `:toggle_default`     — toggle whether Chrome integration is enabled by default.

  ## Eligibility

  Chrome integration requires:
    1. Not running inside WSL (unsupported).
    2. A claude.ai subscription (for external users).

  ## Returned data

  `call/0` returns `{:ok, info}` with the current state (extension installed,
  connected, enabled-by-default, eligibility) so a TUI layer can render the
  menu.
  """

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.State.Store
  alias ClaudeCode.Utils.Auth
  alias ClaudeCode.Utils.Config

  @chrome_extension_url "https://claude.ai/chrome"
  @chrome_permissions_url "https://clau.de/chrome/permissions"
  @chrome_reconnect_url "https://clau.de/chrome/reconnect"
  @chrome_mcp_server_name "claude-in-chrome"

  # ── Types ─────────────────────────────────────────────────────────────────

  @type action ::
          :install_extension
          | :manage_permissions
          | :reconnect
          | :toggle_default

  @type chrome_info :: %{
          extension_installed: boolean(),
          connected: boolean(),
          enabled_by_default: boolean(),
          is_subscriber: boolean(),
          is_wsl: boolean(),
          eligible: boolean()
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Return the current Chrome integration status.
  """
  @spec call() :: {:ok, chrome_info()}
  def call do
    app_state = Store.get()
    config = Config.get_global()

    extension_installed = check_extension_installed()
    is_subscriber = Auth.is_claude_ai_subscriber?()
    is_wsl = is_wsl_environment?()

    chrome_client = Enum.find(app_state.mcp.clients, &(&1[:name] == @chrome_mcp_server_name))
    connected = chrome_client && chrome_client[:type] == "connected"

    eligible = not is_wsl and is_subscriber

    {:ok,
     %{
       extension_installed: extension_installed,
       connected: connected == true,
       enabled_by_default: config[:claude_in_chrome_default_enabled] == true,
       is_subscriber: is_subscriber,
       is_wsl: is_wsl,
       eligible: eligible
     }}
  end

  @doc """
  Perform a Chrome integration action.

  Returns `{:ok, updated_info}` or `{:error, reason}`.
  """
  @spec perform_action(action()) :: {:ok, chrome_info()} | {:error, String.t()}
  def perform_action(:install_extension) do
    open_url(@chrome_extension_url)
    call()
  end

  def perform_action(:manage_permissions) do
    open_url(@chrome_permissions_url)
    call()
  end

  def perform_action(:reconnect) do
    open_url(@chrome_reconnect_url)
    # Re-check extension status after reconnect
    call()
  end

  def perform_action(:toggle_default) do
    config = Config.get_global()
    current = config[:claude_in_chrome_default_enabled] == true

    Config.save_global(fn cfg ->
      Map.put(cfg, :claude_in_chrome_default_enabled, not current)
    end)

    Analytics.log_event("tengu_chrome_toggle_default", %{enabled: not current})

    call()
  end

  @doc """
  Return the URLs used by the Chrome integration for reference.
  """
  @spec urls() :: %{extension: String.t(), permissions: String.t(), reconnect: String.t()}
  def urls do
    %{
      extension: @chrome_extension_url,
      permissions: @chrome_permissions_url,
      reconnect: @chrome_reconnect_url
    }
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp check_extension_installed do
    case Application.get_env(:claude_code, :check_chrome_extension_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  defp is_wsl_environment? do
    System.get_env("WSL_DISTRO_NAME") != nil or
      System.get_env("WSLENV") != nil or
      (System.get_env("HOME") || "") |> String.contains?("/mnt/")
  end

  defp open_url(url) do
    cmd =
      case :os.type() do
        {:win32, _} -> {"cmd", ["/c", "start", url]}
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
      end

    case cmd do
      {bin, args} ->
        Task.start(fn -> System.cmd(bin, args, stderr_to_stdout: true) end)
    end
  rescue
    _ -> :ok
  end
end
