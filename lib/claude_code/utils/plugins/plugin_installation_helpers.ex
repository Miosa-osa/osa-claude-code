defmodule ClaudeCode.Utils.Plugins.PluginInstallationHelpers do
  @moduledoc """
  Shared helper functions for plugin installation.

  Mirrors `plugins/pluginInstallationHelpers.ts`.

  Contains utilities used across the plugin installation system to reduce
  code duplication:

  - `validate_path_within_base/2` — path traversal guard
  - `get_current_timestamp/0` — ISO timestamp
  - `parse_plugin_id/1` — split `"name@marketplace"` into components
  - `install_resolved_plugin/1` — core install logic shared by CLI and UI
  - `cache_and_register_plugin/5` — cache + add to installed_plugins.json
  - `register_plugin_installation/3` — register without caching (local plugins)
  - `install_plugin_from_marketplace/1` — UI wrapper with analytics
  - `format_resolution_error/1` — user-facing resolution failure message
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginLoader
  alias ClaudeCode.Utils.Plugins.PluginVersioning
  alias ClaudeCode.Utils.Plugins.PluginIdentifier
  alias ClaudeCode.Utils.Plugins.Schemas

  # ---------------------------------------------------------------------------
  # Utility helpers
  # ---------------------------------------------------------------------------

  @doc "Return the current date-time as an ISO 8601 string."
  @spec get_current_timestamp() :: String.t()
  def get_current_timestamp do
    DateTime.utc_now() |> DateTime.to_iso8601()
  end

  @doc """
  Validate that a resolved path stays within a base directory.

  Prevents path traversal attacks where malicious paths like
  `"./../../../etc/passwd"` could escape the expected directory.

  Returns the validated absolute path or raises `ArgumentError`.
  """
  @spec validate_path_within_base(String.t(), String.t()) :: String.t()
  def validate_path_within_base(base_path, relative_path) do
    PluginLoader.validate_path_within_base(base_path, relative_path)
  end

  @doc """
  Parse a plugin ID string into name and marketplace components.

  Returns `%{name: name, marketplace: marketplace}` or `nil` if the ID does
  not match the `name@marketplace` format.
  """
  @spec parse_plugin_id(String.t()) :: %{name: String.t(), marketplace: String.t()} | nil
  def parse_plugin_id(plugin_id) when is_binary(plugin_id) do
    case String.split(plugin_id, "@", parts: 2) do
      [name, marketplace] when name != "" and marketplace != "" ->
        %{name: name, marketplace: marketplace}

      _ ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # PluginInstallationInfo
  # ---------------------------------------------------------------------------

  @type plugin_installation_info :: %{
    plugin_id: String.t(),
    install_path: String.t(),
    version: String.t() | nil
  }

  # ---------------------------------------------------------------------------
  # cacheAndRegisterPlugin
  # ---------------------------------------------------------------------------

  @doc """
  Cache a plugin (local or external) and add it to `installed_plugins.json`.

  Combines:
  1. Caching a plugin to `~/.claude/plugins/cache/`
  2. Adding it to the installed plugins registry

  Returns the final install path.
  """
  @spec cache_and_register_plugin(
          String.t(),
          map(),
          Schemas.plugin_scope(),
          String.t() | nil,
          String.t() | nil
        ) :: {:ok, String.t()} | {:error, String.t()}
  def cache_and_register_plugin(
        plugin_id,
        entry,
        scope \\ :user,
        project_path \\ nil,
        local_source_path \\ nil
      ) do
    # For local plugins use the resolved absolute path as the source
    source =
      if is_binary(Map.get(entry, "source") || Map.get(entry, :source)) and local_source_path do
        local_source_path
      else
        Map.get(entry, "source") || Map.get(entry, :source)
      end

    case PluginLoader.cache_plugin(source, manifest: entry) do
      {:error, reason} ->
        {:error, reason}

      {:ok, cache_result} ->
        path_for_git_sha = local_source_path || cache_result.path
        git_commit_sha = cache_result.git_commit_sha || PluginVersioning.get_git_commit_sha(path_for_git_sha)

        entry_version = Map.get(entry, "version") || Map.get(entry, :version)
        version = PluginVersioning.calculate_plugin_version(
          plugin_id,
          source,
          cache_result.manifest,
          path_for_git_sha,
          entry_version,
          cache_result.git_commit_sha
        )

        versioned_path = PluginLoader.get_versioned_cache_path(plugin_id, version)

        final_path =
          if cache_result.path != versioned_path do
            move_to_versioned_path(cache_result.path, versioned_path, plugin_id)
          else
            {:ok, cache_result.path}
          end

        case final_path do
          {:error, reason} -> {:error, reason}
          {:ok, path} ->
            now = get_current_timestamp()

            add_installed_plugin(plugin_id, %{
              version: version,
              installed_at: now,
              last_updated: now,
              install_path: path,
              git_commit_sha: git_commit_sha
            }, scope, project_path)

            {:ok, path}
        end
    end
  end

  defp move_to_versioned_path(cache_path, versioned_path, _plugin_id) do
    File.mkdir_p!(Path.dirname(versioned_path))
    File.rm_rf(versioned_path)

    # Detect if versioned_path is a subdirectory of cache_path
    cache_prefix = if String.ends_with?(cache_path, "/"), do: cache_path, else: cache_path <> "/"
    is_subdir = String.starts_with?(versioned_path, cache_prefix)

    result =
      if is_subdir do
        # Move to temp first to avoid moving a directory into itself
        temp_path = "#{Path.dirname(cache_path)}/.claude-plugin-temp-#{System.system_time(:millisecond)}-#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
        with :ok <- File.rename(cache_path, temp_path),
             :ok <- File.mkdir_p!(Path.dirname(versioned_path)) |> then(fn _ -> :ok end),
             :ok <- File.rename(temp_path, versioned_path) do
          :ok
        end
      else
        File.rename(cache_path, versioned_path)
      end

    case result do
      :ok -> {:ok, versioned_path}
      {:error, reason} -> {:error, "Failed to move plugin to versioned path: #{inspect(reason)}"}
    end
  end

  # Delegate to InstalledPluginsManager when available
  defp add_installed_plugin(plugin_id, info, scope, project_path) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.InstalledPluginsManager) do
      ClaudeCode.Utils.Plugins.InstalledPluginsManager.add_installed_plugin(
        plugin_id, info, scope, project_path
      )
    else
      Logger.debug("InstalledPluginsManager not available, skipping registration for #{plugin_id}")
    end
  end

  # ---------------------------------------------------------------------------
  # registerPluginInstallation
  # ---------------------------------------------------------------------------

  @doc """
  Register a plugin installation without caching.

  Used for local plugins that are already on disk and don't need remote caching.
  External plugins should use `cache_and_register_plugin/5` instead.
  """
  @spec register_plugin_installation(plugin_installation_info(), Schemas.plugin_scope(), String.t() | nil) :: :ok
  def register_plugin_installation(%{plugin_id: plugin_id, install_path: install_path} = info, scope \\ :user, project_path \\ nil) do
    now = get_current_timestamp()
    version = Map.get(info, :version) || "unknown"

    add_installed_plugin(plugin_id, %{
      version: version,
      installed_at: now,
      last_updated: now,
      install_path: install_path
    }, scope, project_path)

    :ok
  end

  # ---------------------------------------------------------------------------
  # InstallCoreResult type
  # ---------------------------------------------------------------------------

  @type install_core_result ::
    {:ok, %{closure: [String.t()], dep_note: String.t()}}
    | {:error, :local_source_no_location, %{plugin_name: String.t()}}
    | {:error, :settings_write_failed, %{message: String.t()}}
    | {:error, :resolution_failed, %{resolution: map()}}
    | {:error, :blocked_by_policy, %{plugin_name: String.t()}}
    | {:error, :dependency_blocked_by_policy, %{plugin_name: String.t(), blocked_dependency: String.t()}}

  # ---------------------------------------------------------------------------
  # formatResolutionError
  # ---------------------------------------------------------------------------

  @doc "Format a failed resolution result into a user-facing message."
  @spec format_resolution_error(map()) :: String.t()
  def format_resolution_error(%{reason: "cycle", chain: chain}) do
    "Dependency cycle: #{Enum.join(chain, " → ")}"
  end

  def format_resolution_error(%{reason: "cross-marketplace", dependency: dep, required_by: required_by}) do
    dep_mkt = PluginIdentifier.parse_plugin_identifier(dep).marketplace

    where = if dep_mkt, do: "marketplace \"#{dep_mkt}\"", else: "a different marketplace"

    hint =
      if dep_mkt do
        " Add \"#{dep_mkt}\" to allowCrossMarketplaceDependenciesOn in the ROOT marketplace's marketplace.json (the marketplace of the plugin you're installing — only its allowlist applies; no transitive trust)."
      else
        ""
      end

    "Dependency \"#{dep}\" (required by #{required_by}) is in #{where}, which is not in the allowlist — cross-marketplace dependencies are blocked by default. Install it manually first.#{hint}"
  end

  def format_resolution_error(%{reason: "not-found", missing: missing, required_by: required_by}) do
    %{marketplace: dep_mkt} = PluginIdentifier.parse_plugin_identifier(missing)

    if dep_mkt do
      "Dependency \"#{missing}\" (required by #{required_by}) not found. Is the \"#{dep_mkt}\" marketplace added?"
    else
      "Dependency \"#{missing}\" (required by #{required_by}) not found in any configured marketplace"
    end
  end

  def format_resolution_error(resolution) do
    "Resolution failed: #{inspect(resolution)}"
  end

  # ---------------------------------------------------------------------------
  # installResolvedPlugin — core install logic
  # ---------------------------------------------------------------------------

  @doc """
  Core plugin install logic, shared by the CLI path and the interactive UI path.

  Given a pre-resolved marketplace entry:
  1. Guards against local-source plugins without a marketplace install location
  2. Resolves the transitive dependency closure
  3. Writes the entire closure to enabledPlugins in one settings update
  4. Caches each closure member (downloads/copies sources as needed)
  5. Clears memoization caches

  Returns a structured `t:install_core_result/0`.
  """
  @spec install_resolved_plugin(%{
    plugin_id: String.t(),
    entry: map(),
    scope: :user | :project | :local,
    marketplace_install_location: String.t() | nil
  }) :: install_core_result()
  def install_resolved_plugin(%{
    plugin_id: plugin_id,
    entry: entry,
    scope: scope,
    marketplace_install_location: marketplace_install_location
  }) do
    setting_source = PluginIdentifier.scope_to_setting_source(scope)
    entry_source = Map.get(entry, "source") || Map.get(entry, :source)

    # Policy guard
    if plugin_blocked_by_policy?(plugin_id) do
      return_error(:blocked_by_policy, %{plugin_name: Map.get(entry, "name", plugin_id)})
    else
      # Guard against local-source plugins without marketplace install location
      if Schemas.local_plugin_source?(entry_source) and not marketplace_install_location do
        return_error(:local_source_no_location, %{plugin_name: Map.get(entry, "name", plugin_id)})
      else
        perform_install(plugin_id, entry, scope, setting_source, marketplace_install_location)
      end
    end
  end

  defp perform_install(plugin_id, entry, scope, setting_source, marketplace_install_location) do
    # Resolve dependency closure
    case resolve_dependency_closure(plugin_id, entry, setting_source) do
      {:error, reason} ->
        return_error(:resolution_failed, %{resolution: reason})

      {:ok, closure} ->
        # Check policy for all dependencies
        blocked_dep = Enum.find(closure, fn id ->
          id != plugin_id and plugin_blocked_by_policy?(id)
        end)

        if blocked_dep do
          return_error(:dependency_blocked_by_policy, %{
            plugin_name: Map.get(entry, "name", plugin_id),
            blocked_dependency: blocked_dep
          })
        else
          write_and_cache_closure(plugin_id, entry, scope, setting_source, marketplace_install_location, closure)
        end
    end
  end

  defp write_and_cache_closure(plugin_id, entry, scope, setting_source, marketplace_install_location, closure) do
    # Write entire closure to settings
    case write_enabled_plugins(setting_source, closure) do
      {:error, msg} ->
        return_error(:settings_write_failed, %{message: msg})

      :ok ->
        # Cache each closure member
        project_path = if scope != :user, do: get_cwd(), else: nil
        cache_closure(plugin_id, entry, marketplace_install_location, closure, scope, project_path)

        clear_all_caches()

        dep_note = format_dependency_count_suffix(Enum.filter(closure, &(&1 != plugin_id)))
        {:ok, %{closure: closure, dep_note: dep_note}}
    end
  end

  defp cache_closure(plugin_id, root_entry, marketplace_install_location, closure, scope, project_path) do
    dep_info = if marketplace_install_location do
      %{plugin_id => %{entry: root_entry, marketplace_install_location: marketplace_install_location}}
    else
      %{}
    end

    Enum.each(closure, fn id ->
      info = Map.get(dep_info, id)

      cond do
        info && is_map(info) ->
          entry = info.entry
          mkt_location = info.marketplace_install_location
          entry_source = Map.get(entry, "source") || Map.get(entry, :source)

          local_source_path =
            if Schemas.local_plugin_source?(entry_source) do
              validate_path_within_base(mkt_location, entry_source)
            end

          cache_and_register_plugin(id, entry, scope, project_path, local_source_path)

        id == plugin_id ->
          # Root not pre-seeded
          Logger.debug("Skipping cache for #{id} — no install info available")

        true ->
          Logger.debug("Skipping #{id} — no install info available")
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Dependency resolution (delegates to DependencyResolver when available)
  # ---------------------------------------------------------------------------

  defp resolve_dependency_closure(plugin_id, _entry, _setting_source) do
    # Trivial single-plugin closure when DependencyResolver is not available
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.DependencyResolver) do
      ClaudeCode.Utils.Plugins.DependencyResolver.resolve_dependency_closure(plugin_id)
    else
      {:ok, [plugin_id]}
    end
  end

  defp plugin_blocked_by_policy?(_plugin_id) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.PluginPolicy) do
      ClaudeCode.Utils.Plugins.PluginPolicy.plugin_blocked_by_policy?(_plugin_id)
    else
      false
    end
  end

  defp write_enabled_plugins(setting_source, closure) do
    alias ClaudeCode.Utils.Settings.Settings

    current = (Settings.get_settings_for_source(setting_source) || %{})
    current_enabled = Map.get(current, "enabledPlugins") || Map.get(current, :enabled_plugins) || %{}

    closure_map = Map.new(closure, fn id -> {id, true} end)
    new_enabled = Map.merge(current_enabled, closure_map)

    case Settings.update_settings_for_source(setting_source, %{"enabledPlugins" => new_enabled}) do
      {:ok, _} -> :ok
      {:error, e} when is_exception(e) -> {:error, Exception.message(e)}
      {:error, msg} -> {:error, to_string(msg)}
      :ok -> :ok
    end
  end

  defp clear_all_caches do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.CacheUtils) do
      ClaudeCode.Utils.Plugins.CacheUtils.clear_all_caches()
    end
  end

  defp get_cwd do
    if Code.ensure_loaded?(ClaudeCode.Utils.Cwd) do
      ClaudeCode.Utils.Cwd.get_cwd()
    else
      File.cwd!()
    end
  end

  defp format_dependency_count_suffix([]), do: ""
  defp format_dependency_count_suffix([_one]), do: " (and 1 dependency)"
  defp format_dependency_count_suffix(deps), do: " (and #{length(deps)} dependencies)"

  defp return_error(reason, details) do
    {:error, reason, details}
  end

  # ---------------------------------------------------------------------------
  # installPluginFromMarketplace — UI wrapper
  # ---------------------------------------------------------------------------

  @type install_plugin_params :: %{
    plugin_id: String.t(),
    entry: map(),
    marketplace_name: String.t(),
    scope: :user | :project | :local,
    trigger: :hint | :user
  }

  @doc """
  Install a single plugin from a marketplace with the specified scope.

  Interactive-UI wrapper around `install_resolved_plugin/1` — adds error
  message formatting and telemetry logging.

  Returns `{:ok, message}` or `{:error, error_message}`.
  """
  @spec install_plugin_from_marketplace(install_plugin_params()) ::
          {:ok, String.t()} | {:error, String.t()}
  def install_plugin_from_marketplace(%{
    plugin_id: plugin_id,
    entry: entry,
    marketplace_name: marketplace_name,
    scope: scope,
    trigger: trigger
  }) do
    scope = scope || :user
    trigger = trigger || :user

    try do
      # Look up marketplace install location for local-source plugins
      marketplace_install_location = lookup_marketplace_install_location(plugin_id)

      result = install_resolved_plugin(%{
        plugin_id: plugin_id,
        entry: entry,
        scope: scope,
        marketplace_install_location: marketplace_install_location
      })

      case result do
        {:ok, %{dep_note: dep_note}} ->
          entry_name = Map.get(entry, "name") || Map.get(entry, :name, plugin_id)
          {:ok, "Installed #{entry_name}#{dep_note}. Run /reload-plugins to activate."}

        {:error, :local_source_no_location, %{plugin_name: name}} ->
          {:error, "Cannot install local plugin \"#{name}\" without marketplace install location"}

        {:error, :settings_write_failed, %{message: msg}} ->
          {:error, "Failed to update settings: #{msg}"}

        {:error, :resolution_failed, %{resolution: r}} ->
          {:error, format_resolution_error(r)}

        {:error, :blocked_by_policy, %{plugin_name: name}} ->
          {:error, "Plugin \"#{name}\" is blocked by your organization's policy and cannot be installed"}

        {:error, :dependency_blocked_by_policy, %{plugin_name: name, blocked_dependency: dep}} ->
          {:error, "Cannot install \"#{name}\": dependency \"#{dep}\" is blocked by your organization's policy"}
      end
    rescue
      e ->
        Logger.error("Failed to install plugin: #{Exception.message(e)}")
        {:error, "Failed to install: #{Exception.message(e)}"}
    end
  end

  defp lookup_marketplace_install_location(plugin_id) do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) do
      case ClaudeCode.Utils.Plugins.MarketplaceManager.get_plugin_by_id(plugin_id) do
        {:ok, %{marketplace_install_location: loc}} -> loc
        _ -> nil
      end
    else
      nil
    end
  end
end
