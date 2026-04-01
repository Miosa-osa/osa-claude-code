defmodule ClaudeCode.Services.Plugins do
  @moduledoc """
  Top-level facade for the plugin management subsystem.

  `ClaudeCode.Commands.ReloadPlugins` and other callers use this module to
  interact with plugins without knowing the internal sub-module structure.

  All functions delegate to `ClaudeCode.Services.Plugins.Manager`.

  ## Key function

  `refresh_active_plugins/1` is the primary entry point.  It triggers a
  reload of the active plugin set and returns a summary map that the
  `/reload-plugins` command formats into a human-readable message.

  The summary map has the following integer keys (all default to `0`):

    * `:enabled_count`  — plugins successfully loaded
    * `:command_count`  — slash-commands contributed by plugins
    * `:agent_count`    — agent definitions contributed by plugins
    * `:hook_count`     — hooks contributed by plugins
    * `:mcp_count`      — MCP servers contributed by plugins
    * `:lsp_count`      — LSP servers contributed by plugins
    * `:error_count`    — plugins that failed to load
  """

  alias ClaudeCode.Services.Plugins.Manager

  require Logger

  # ── Types ────────────────────────────────────────────────────────────────────

  @type refresh_result :: %{
          optional(:enabled_count) => non_neg_integer(),
          optional(:command_count) => non_neg_integer(),
          optional(:agent_count) => non_neg_integer(),
          optional(:hook_count) => non_neg_integer(),
          optional(:mcp_count) => non_neg_integer(),
          optional(:lsp_count) => non_neg_integer(),
          optional(:error_count) => non_neg_integer()
        }

  # ── Public API ────────────────────────────────────────────────────────────────

  @doc """
  Reload the active plugin set by invoking the configured refresh function
  and return a summary map.

  `set_app_state_fn` is a 1-arity function that accepts an updater function
  `(state -> state)` and applies it to the current application state.  This
  mirrors the `setAppState` callback from the TypeScript `refreshActivePlugins`
  signature and lets the reload command update global state without this module
  needing to know about the state store.

  If no `:refresh_active_plugins_fn` is configured in the application
  environment, a no-op summary is returned so the command always completes
  without crashing.
  """
  @spec refresh_active_plugins((( map() -> map()) -> :ok)) :: refresh_result()
  def refresh_active_plugins(set_app_state_fn) when is_function(set_app_state_fn, 1) do
    case Application.get_env(:claude_code, :refresh_active_plugins_with_state_fn) do
      f when is_function(f, 1) ->
        case f.(set_app_state_fn) do
          result when is_map(result) -> result
          _ -> empty_result()
        end

      _ ->
        Logger.debug("[Services.Plugins] refresh_active_plugins — no callback configured, returning empty result")
        empty_result()
    end
  end

  @doc """
  Perform background marketplace installations.

  Delegates to `Manager.perform_background_installations/2`.
  """
  @spec perform_background_installations(
          status_cb :: (Manager.progress_event() -> any()),
          set_needs_refresh_cb :: (boolean() -> any())
        ) :: {:ok, Manager.reconcile_result()} | {:error, term()}
  defdelegate perform_background_installations(
                status_cb \\ fn _ -> :ok end,
                set_needs_refresh_cb \\ fn _ -> :ok end
              ),
              to: Manager

  @doc """
  Install a plugin by reference string (e.g. `"my-plugin@my-marketplace"`).
  Delegates to `Manager.install_plugin/1`.
  """
  @spec install_plugin(String.t()) :: :ok | {:error, String.t()}
  defdelegate install_plugin(plugin_ref), to: Manager

  @doc """
  Remove a plugin by reference string.
  Delegates to `Manager.remove_plugin/1`.
  """
  @spec remove_plugin(String.t()) :: :ok | {:error, String.t()}
  defdelegate remove_plugin(plugin_ref), to: Manager

  @doc """
  List all currently installed plugin names.
  Delegates to `Manager.list_installed_plugins/0`.
  """
  @spec list_installed_plugins() :: [String.t()]
  defdelegate list_installed_plugins(), to: Manager

  @doc """
  Check whether a specific plugin is installed.
  Delegates to `Manager.plugin_installed?/1`.
  """
  @spec plugin_installed?(String.t()) :: boolean()
  defdelegate plugin_installed?(plugin_ref), to: Manager

  # ── Private ────────────────────────────────────────────────────────────────

  defp empty_result do
    %{
      enabled_count: 0,
      command_count: 0,
      agent_count: 0,
      hook_count: 0,
      mcp_count: 0,
      lsp_count: 0,
      error_count: 0
    }
  end
end
