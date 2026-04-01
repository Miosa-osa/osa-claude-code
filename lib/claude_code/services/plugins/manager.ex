defmodule ClaudeCode.Services.Plugins.Manager do
  @moduledoc """
  Plugin and marketplace installation manager.

  Handles:
  - Loading the declared marketplace list from settings
  - Diffing declared vs installed marketplaces (missing / source-changed)
  - Reconciling marketplaces (clone/update from git remote)
  - Auto-refreshing active plugins after new marketplace installations
  - Emitting installation progress events for UI updates

  ## Background installation

  `perform_background_installations/1` is the main entry point. It is called
  once during CLI startup and:
  1. Computes which marketplaces are missing or have a changed source URL.
  2. Emits `:pending` status for each affected marketplace.
  3. Runs reconciliation — cloning or re-cloning from git.
  4. For new installs, calls `refresh_active_plugins/0` to reload the plugin
     cache immediately (avoids "plugin not found" errors on first use).
  5. For updates only, sets a `needs_refresh` flag so the user can reload
     manually with `/reload-plugins`.

  ## Progress events

  Progress callbacks receive one of:
  - `{:installing, name}` — marketplace clone started
  - `{:installed, name}` — marketplace clone succeeded
  - `{:failed, name, error_message}` — clone failed

  Ported from: src/services/plugins/PluginInstallationManager.ts,
               pluginOperations.ts, pluginCliCommands.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Types ────────────────────────────────────────────────────────────────

  @type install_status :: :pending | :installing | :installed | :failed

  @type marketplace_status :: %{
          name: String.t(),
          status: install_status(),
          error: String.t() | nil
        }

  @type reconcile_result :: %{
          installed: [String.t()],
          updated: [String.t()],
          failed: [String.t()],
          up_to_date: [String.t()]
        }

  @type progress_event ::
          {:installing, name :: String.t()}
          | {:installed, name :: String.t()}
          | {:failed, name :: String.t(), error :: String.t()}

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Perform background plugin/marketplace installations.

  `status_cb` is called on each progress event.
  `set_needs_refresh_cb` is called with `true` when a reload is recommended.

  Returns `{:ok, reconcile_result()}` or `{:error, reason}`.
  """
  @spec perform_background_installations(
          status_cb :: (progress_event() -> any()),
          set_needs_refresh_cb :: (boolean() -> any())
        ) :: {:ok, reconcile_result()} | {:error, term()}
  def perform_background_installations(status_cb \\ fn _ -> :ok end, set_needs_refresh_cb \\ fn _ -> :ok end) do
    Logger.debug("[Plugins.Manager] perform_background_installations called")

    try do
      declared = get_declared_marketplaces()
      materialized = load_known_marketplaces_config()
      diff = diff_marketplaces(declared, materialized)
      pending_names = diff.missing ++ Enum.map(diff.source_changed, & &1.name)

      if pending_names == [] do
        Logger.debug("[Plugins.Manager] No marketplaces to install")
        {:ok, empty_reconcile_result()}
      else
        Logger.debug("[Plugins.Manager] Installing #{length(pending_names)} marketplace(s)")

        result = reconcile_marketplaces(diff, status_cb)

        metrics = %{
          installed_count: length(result.installed),
          updated_count: length(result.updated),
          failed_count: length(result.failed),
          up_to_date_count: length(result.up_to_date)
        }

        Analytics.log_event("tengu_marketplace_background_install", metrics)

        cond do
          result.installed != [] ->
            Logger.debug("[Plugins.Manager] Auto-refreshing plugins after #{length(result.installed)} new install(s)")
            clear_marketplaces_cache()

            case refresh_active_plugins() do
              :ok ->
                :ok

              {:error, reason} ->
                Logger.warning("[Plugins.Manager] Auto-refresh failed: #{inspect(reason)}")
                clear_plugin_cache()
                set_needs_refresh_cb.(true)
            end

          result.updated != [] ->
            clear_marketplaces_cache()
            clear_plugin_cache()
            set_needs_refresh_cb.(true)

          true ->
            :ok
        end

        {:ok, result}
      end
    rescue
      e ->
        Logger.error("[Plugins.Manager] Unexpected error: #{Exception.message(e)}")
        {:error, e}
    end
  end

  @doc """
  Install a plugin by name (e.g. `"my-plugin@my-marketplace"`).

  Returns `:ok` or `{:error, reason}`.
  """
  @spec install_plugin(plugin_ref :: String.t()) :: :ok | {:error, String.t()}
  def install_plugin(plugin_ref) do
    Logger.debug("[Plugins.Manager] Installing plugin: #{plugin_ref}")

    case plugin_installer_fn().(plugin_ref) do
      :ok ->
        clear_plugin_cache()
        :ok

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Remove a plugin by name.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec remove_plugin(plugin_ref :: String.t()) :: :ok | {:error, String.t()}
  def remove_plugin(plugin_ref) do
    Logger.debug("[Plugins.Manager] Removing plugin: #{plugin_ref}")

    case plugin_remover_fn().(plugin_ref) do
      :ok ->
        clear_plugin_cache()
        :ok

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Return the list of currently installed plugin names.
  """
  @spec list_installed_plugins() :: [String.t()]
  def list_installed_plugins do
    case Application.get_env(:claude_code, :list_plugins_fn) do
      f when is_function(f, 0) -> f.()
      _ -> []
    end
  end

  @doc """
  Check whether a specific plugin is installed.
  """
  @spec plugin_installed?(plugin_ref :: String.t()) :: boolean()
  def plugin_installed?(plugin_ref) do
    plugin_ref in list_installed_plugins()
  end

  # ── Diff & reconcile ────────────────────────────────────────────────────

  @doc """
  Compute the diff between declared and materialized marketplaces.

  Returns `%{missing: [...], source_changed: [...], up_to_date: [...]}`.
  """
  @spec diff_marketplaces(declared :: [map()], materialized :: map()) :: map()
  def diff_marketplaces(declared, materialized) do
    Enum.reduce(declared, %{missing: [], source_changed: [], up_to_date: []}, fn decl, acc ->
      name = decl.name

      case Map.get(materialized, name) do
        nil ->
          %{acc | missing: acc.missing ++ [name]}

        existing ->
          if existing[:source] != decl[:source] do
            %{acc | source_changed: acc.source_changed ++ [%{name: name, old: existing[:source], new: decl[:source]}]}
          else
            %{acc | up_to_date: acc.up_to_date ++ [name]}
          end
      end
    end)
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp reconcile_marketplaces(diff, status_cb) do
    installed = reconcile_group(diff.missing, :install, status_cb)
    updated = reconcile_group(Enum.map(diff.source_changed, & &1.name), :update, status_cb)

    %{
      installed: Enum.filter(installed, &match?({:ok, _}, &1)) |> Enum.map(fn {:ok, n} -> n end),
      updated: Enum.filter(updated, &match?({:ok, _}, &1)) |> Enum.map(fn {:ok, n} -> n end),
      failed:
        (Enum.filter(installed, &match?({:error, _, _}, &1)) ++
           Enum.filter(updated, &match?({:error, _, _}, &1)))
        |> Enum.map(fn {:error, n, _} -> n end),
      up_to_date: diff.up_to_date
    }
  end

  defp reconcile_group(names, _op, status_cb) do
    Enum.map(names, fn name ->
      status_cb.({:installing, name})

      case marketplace_clone_fn().(name) do
        :ok ->
          status_cb.({:installed, name})
          {:ok, name}

        {:error, reason} ->
          error_str = to_string(reason)
          status_cb.({:failed, name, error_str})
          {:error, name, error_str}
      end
    end)
  end

  defp get_declared_marketplaces do
    case Application.get_env(:claude_code, :get_declared_marketplaces_fn) do
      f when is_function(f, 0) -> f.()
      _ -> []
    end
  end

  defp load_known_marketplaces_config do
    case Application.get_env(:claude_code, :load_marketplaces_config_fn) do
      f when is_function(f, 0) -> f.()
      _ -> %{}
    end
  end

  defp clear_marketplaces_cache do
    case Application.get_env(:claude_code, :clear_marketplaces_cache_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp clear_plugin_cache do
    case Application.get_env(:claude_code, :clear_plugin_cache_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp refresh_active_plugins do
    case Application.get_env(:claude_code, :refresh_active_plugins_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp marketplace_clone_fn do
    Application.get_env(:claude_code, :marketplace_clone_fn, fn _name -> :ok end)
  end

  defp plugin_installer_fn do
    Application.get_env(:claude_code, :plugin_installer_fn, fn _ref -> :ok end)
  end

  defp plugin_remover_fn do
    Application.get_env(:claude_code, :plugin_remover_fn, fn _ref -> :ok end)
  end

  defp empty_reconcile_result do
    %{installed: [], updated: [], failed: [], up_to_date: []}
  end
end
