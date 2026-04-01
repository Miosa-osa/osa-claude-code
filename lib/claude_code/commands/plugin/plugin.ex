defmodule ClaudeCode.Commands.Plugin do
  @moduledoc """
  /plugin command — manage Claude Code plugins and marketplaces.

  Ported from: src/commands/plugin/ (18 files):
    plugin.tsx, PluginSettings.tsx, BrowseMarketplace.tsx,
    ManagePlugins.tsx, DiscoverPlugins.tsx, AddMarketplace.tsx,
    ManageMarketplaces.tsx, ValidatePlugin.tsx, PluginErrors.tsx,
    PluginOptionsFlow.tsx, PluginTrustWarning.tsx, PluginOptionsDialog.tsx,
    pluginDetailsHelpers.tsx, UnifiedInstalledCell.tsx,
    usePagination.ts, parseArgs.ts, index.tsx

  ## Sub-commands

      /plugin                           Open the plugin settings menu
      /plugin install [plugin[@mkt]]    Browse marketplace or install directly
      /plugin manage                    Manage installed plugins
      /plugin uninstall <plugin>        Uninstall a plugin
      /plugin enable <plugin>           Re-enable a disabled plugin
      /plugin disable <plugin>          Disable without uninstalling
      /plugin validate [path]           Validate a plugin package
      /plugin marketplace add <src>     Add a marketplace source
      /plugin marketplace remove <mkt>  Remove a marketplace source
      /plugin marketplace update <mkt>  Refresh a marketplace from upstream
      /plugin marketplace list          List configured marketplaces
      /plugin help                      Show usage

  ## Data model

  Plugins are identified by `"<name>@<marketplace_name>"` strings (plugin IDs).
  Each plugin can be:
    - `enabled` — loaded and active
    - `disabled` — installed but not loaded
    - installed at `:local`, `:user`, or `:project` scope

  ## Marketplace sources

  Marketplaces are git repositories (or file paths) that contain a
  `marketplace.json` manifest listing available plugins. They are stored in
  `~/.claude/settings.json` under `extraKnownMarketplaces`.
  """

  require Logger

  alias ClaudeCode.Commands.Plugin.ParseArgs
  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Services.Plugins.Manager, as: PluginsManager
  alias ClaudeCode.State.Store

  @help_text """
  Usage: /plugin [command] [options]

  Commands:
    install [target]          Browse or install plugins
    manage                    Manage installed plugins
    uninstall <plugin>        Uninstall a plugin
    enable <plugin>           Enable a disabled plugin
    disable <plugin>          Disable a plugin
    validate [path]           Validate a local plugin package
    marketplace add <source>  Add a marketplace
    marketplace remove <mkt>  Remove a marketplace
    marketplace update <mkt>  Refresh a marketplace from git
    marketplace list          List configured marketplaces
    help                      Show this help

  Examples:
    /plugin install                       Browse the official marketplace
    /plugin install my-plugin             Install by name
    /plugin install my-plugin@my-mkt      Install from a specific marketplace
    /plugin marketplace add owner/repo    Add a GitHub marketplace
    /plugin manage                        Manage all installed plugins
  """

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Handle the /plugin command. Returns a tagged result.

  Result types:
    - `{:ok, :menu}` — show the interactive settings menu
    - `{:ok, :help, text}` — print help text
    - `{:ok, :list, %{plugins: [...], marketplaces: [...]}}` — structured data
    - `{:ok, :done, message}` — operation completed, show message
    - `{:error, message}` — operation failed
  """
  @spec call(String.t() | nil) ::
          {:ok, :menu}
          | {:ok, :help, String.t()}
          | {:ok, :list, map()}
          | {:ok, :done, String.t()}
          | {:error, String.t()}
  def call(args \\ nil) do
    args
    |> ParseArgs.parse()
    |> dispatch()
  end

  # ── Dispatch ──────────────────────────────────────────────────────────────

  defp dispatch(%{type: :menu}), do: {:ok, :menu}
  defp dispatch(%{type: :help}), do: {:ok, :help, @help_text}

  defp dispatch(%{type: :manage}) do
    {:ok, plugins} = list_plugins()
    {:ok, :list, plugins}
  end

  defp dispatch(%{type: :install, plugin: nil, marketplace: nil}) do
    # No target — show the discover/browse view
    {:ok, :menu}
  end

  defp dispatch(%{type: :install, plugin: nil, marketplace: marketplace}) when not is_nil(marketplace) do
    # Marketplace URL/path given — add it and then browse
    case add_marketplace_source(marketplace) do
      {:ok, name} ->
        Analytics.log_event("tengu_plugin_marketplace_added", %{source: "install_cmd"})
        {:ok, :done, "Marketplace \"#{name}\" added. Run /plugin to browse plugins."}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dispatch(%{type: :install, plugin: plugin_name, marketplace: marketplace}) when not is_nil(plugin_name) do
    plugin_id =
      if marketplace,
        do: "#{plugin_name}@#{marketplace}",
        else: resolve_plugin_id(plugin_name)

    install_plugin(plugin_id)
  end

  defp dispatch(%{type: :uninstall, plugin: nil}) do
    {:error, "Usage: /plugin uninstall <plugin-name>"}
  end

  defp dispatch(%{type: :uninstall, plugin: plugin_ref}) do
    case uninstall_plugin(plugin_ref) do
      :ok ->
        Analytics.log_event("tengu_plugin_uninstalled", %{})
        {:ok, :done, "Plugin \"#{plugin_ref}\" uninstalled."}

      {:error, reason} ->
        {:error, "Failed to uninstall plugin: #{reason}"}
    end
  end

  defp dispatch(%{type: :enable, plugin: nil}) do
    {:error, "Usage: /plugin enable <plugin-name>"}
  end

  defp dispatch(%{type: :enable, plugin: plugin_ref}) do
    case enable_plugin(plugin_ref) do
      :ok ->
        Analytics.log_event("tengu_plugin_enabled", %{})
        {:ok, :done, "Plugin \"#{plugin_ref}\" enabled. Run /reload-plugins to apply."}

      {:error, reason} ->
        {:error, "Failed to enable plugin: #{reason}"}
    end
  end

  defp dispatch(%{type: :disable, plugin: nil}) do
    {:error, "Usage: /plugin disable <plugin-name>"}
  end

  defp dispatch(%{type: :disable, plugin: plugin_ref}) do
    case disable_plugin(plugin_ref) do
      :ok ->
        Analytics.log_event("tengu_plugin_disabled", %{})
        {:ok, :done, "Plugin \"#{plugin_ref}\" disabled. Run /reload-plugins to apply."}

      {:error, reason} ->
        {:error, "Failed to disable plugin: #{reason}"}
    end
  end

  defp dispatch(%{type: :validate, path: path}) do
    case validate_plugin(path) do
      {:ok, result} ->
        {:ok, :done, format_validate_result(result)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dispatch(%{type: :marketplace, action: nil}) do
    {:ok, :menu}
  end

  defp dispatch(%{type: :marketplace, action: :list}) do
    case load_known_marketplaces() do
      {:ok, marketplaces} when map_size(marketplaces) == 0 ->
        {:ok, :done, "No marketplaces configured."}

      {:ok, marketplaces} ->
        names = Map.keys(marketplaces)
        list = Enum.map_join(names, "\n", fn name -> "  \u2022 #{name}" end)
        {:ok, :done, "Configured marketplaces:\n#{list}"}

      {:error, reason} ->
        {:error, "Failed to load marketplaces: #{reason}"}
    end
  end

  defp dispatch(%{type: :marketplace, action: :add, target: nil}) do
    {:error, "Usage: /plugin marketplace add <source>  (owner/repo, https://..., or ./path)"}
  end

  defp dispatch(%{type: :marketplace, action: :add, target: source}) do
    case add_marketplace_source(source) do
      {:ok, name} ->
        Analytics.log_event("tengu_plugin_marketplace_added", %{source: "marketplace_cmd"})
        {:ok, :done, "Marketplace \"#{name}\" added successfully."}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dispatch(%{type: :marketplace, action: :remove, target: nil}) do
    {:error, "Usage: /plugin marketplace remove <marketplace-name>"}
  end

  defp dispatch(%{type: :marketplace, action: :remove, target: name}) do
    case remove_marketplace_source(name) do
      :ok ->
        Analytics.log_event("tengu_plugin_marketplace_removed", %{})
        {:ok, :done, "Marketplace \"#{name}\" removed."}

      {:error, reason} ->
        {:error, "Failed to remove marketplace: #{reason}"}
    end
  end

  defp dispatch(%{type: :marketplace, action: :update, target: nil}) do
    {:error, "Usage: /plugin marketplace update <marketplace-name>"}
  end

  defp dispatch(%{type: :marketplace, action: :update, target: name}) do
    case refresh_marketplace(name) do
      :ok ->
        Analytics.log_event("tengu_plugin_marketplace_refreshed", %{})
        {:ok, :done, "Marketplace \"#{name}\" refreshed from upstream."}

      {:error, reason} ->
        {:error, "Failed to refresh marketplace: #{reason}"}
    end
  end

  # ── Plugin operations ─────────────────────────────────────────────────────

  defp install_plugin(plugin_id) do
    case PluginsManager.install_plugin(plugin_id) do
      :ok ->
        Analytics.log_event("tengu_plugin_installed", %{})
        {:ok, :done, "Plugin \"#{plugin_id}\" installed. Run /reload-plugins to activate."}

      {:error, reason} ->
        {:error, "Failed to install plugin \"#{plugin_id}\": #{reason}"}
    end
  end

  defp uninstall_plugin(plugin_ref) do
    PluginsManager.remove_plugin(plugin_ref)
  end

  defp enable_plugin(plugin_ref) do
    case Application.get_env(:claude_code, :enable_plugin_fn) do
      f when is_function(f, 1) ->
        case f.(plugin_ref) do
          %{success: true} -> :ok
          %{success: false, message: msg} -> {:error, msg}
          :ok -> :ok
          _ -> {:error, "Unknown error"}
        end

      _ ->
        {:error, "Plugin enable operation not available"}
    end
  end

  defp disable_plugin(plugin_ref) do
    case Application.get_env(:claude_code, :disable_plugin_fn) do
      f when is_function(f, 1) ->
        case f.(plugin_ref) do
          %{success: true} -> :ok
          %{success: false, message: msg} -> {:error, msg}
          :ok -> :ok
          _ -> {:error, "Unknown error"}
        end

      _ ->
        {:error, "Plugin disable operation not available"}
    end
  end

  defp validate_plugin(path) do
    dir = path || File.cwd!()

    unless File.dir?(dir) do
      {:error, "Path not found: #{dir}"}
    else
      manifest_path = Path.join(dir, "plugin.json")

      if not File.exists?(manifest_path) do
        {:error, "No plugin.json found in #{dir}"}
      else
        case File.read(manifest_path) |> then(fn {:ok, c} -> Jason.decode(c); other -> other end) do
          {:ok, manifest} ->
            errors = validate_manifest(manifest)
            {:ok, %{path: dir, manifest: manifest, errors: errors}}

          {:error, reason} ->
            {:error, "Failed to parse plugin.json: #{inspect(reason)}"}
        end
      end
    end
  end

  defp validate_manifest(manifest) do
    errors = []

    errors =
      if not is_binary(manifest["name"]) or manifest["name"] == "",
        do: errors ++ ["Missing or invalid \"name\" field"],
        else: errors

    errors =
      if not is_binary(manifest["version"]),
        do: errors ++ ["Missing or invalid \"version\" field"],
        else: errors

    errors
  end

  defp format_validate_result(%{errors: [], path: path}) do
    "Plugin at #{path} is valid."
  end

  defp format_validate_result(%{errors: errors, path: path}) do
    issues = Enum.map_join(errors, "\n", &"  \u2022 #{&1}")
    "Plugin at #{path} has #{length(errors)} validation error(s):\n#{issues}"
  end

  # ── Marketplace operations ─────────────────────────────────────────────────

  defp add_marketplace_source(source) do
    case parse_marketplace_input(source) do
      nil ->
        {:error,
         "Invalid marketplace source format. Try: owner/repo, https://..., or ./path"}

      parsed ->
        case Application.get_env(:claude_code, :add_marketplace_source_fn) do
          f when is_function(f, 2) ->
            case f.(parsed, fn _msg -> :ok end) do
              {:ok, name} ->
                clear_all_caches()
                {:ok, name}

              :ok ->
                clear_all_caches()
                {:ok, source}

              {:error, reason} ->
                {:error, "Failed to add marketplace: #{inspect(reason)}"}
            end

          _ ->
            {:error, "Marketplace operations not available in this environment"}
        end
    end
  end

  defp remove_marketplace_source(name) do
    case Application.get_env(:claude_code, :remove_marketplace_source_fn) do
      f when is_function(f, 1) ->
        case f.(name) do
          :ok ->
            clear_all_caches()
            :ok

          {:error, reason} ->
            {:error, inspect(reason)}
        end

      _ ->
        {:error, "Marketplace operations not available in this environment"}
    end
  end

  defp refresh_marketplace(name) do
    case Application.get_env(:claude_code, :refresh_marketplace_fn) do
      f when is_function(f, 2) ->
        case f.(name, fn _msg -> :ok end) do
          :ok ->
            clear_all_caches()
            :ok

          {:error, reason} ->
            {:error, inspect(reason)}
        end

      _ ->
        {:error, "Marketplace operations not available in this environment"}
    end
  end

  defp load_known_marketplaces do
    case Application.get_env(:claude_code, :load_marketplaces_config_fn) do
      f when is_function(f, 0) -> {:ok, f.()}
      _ -> {:ok, %{}}
    end
  end

  defp list_plugins do
    app_state = Store.get()

    {:ok,
     %{
       plugins: %{
         enabled: app_state.plugins.enabled,
         disabled: app_state.plugins.disabled,
         errors: app_state.plugins.errors
       },
       marketplaces: list_marketplace_names()
     }}
  end

  defp list_marketplace_names do
    case Application.get_env(:claude_code, :load_marketplaces_config_fn) do
      f when is_function(f, 0) -> Map.keys(f.())
      _ -> []
    end
  end

  defp resolve_plugin_id(plugin_name) do
    # Check if any known marketplace has this plugin; default to name-only
    case Application.get_env(:claude_code, :find_plugin_in_marketplaces_fn) do
      f when is_function(f, 1) ->
        case f.(plugin_name) do
          {:ok, id} -> id
          _ -> plugin_name
        end

      _ ->
        plugin_name
    end
  end

  defp parse_marketplace_input(input) do
    cond do
      # GitHub shorthand: owner/repo
      Regex.match?(~r|^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$|, input) ->
        %{source: "github", repo: input}

      # HTTPS URL
      String.starts_with?(input, "https://") ->
        %{source: "https", url: input}

      # HTTP URL
      String.starts_with?(input, "http://") ->
        %{source: "http", url: input}

      # File path
      String.starts_with?(input, "file://") ->
        path = String.replace_prefix(input, "file://", "")
        %{source: "file", path: path}

      String.starts_with?(input, "./") or String.starts_with?(input, "/") ->
        %{source: "file", path: input}

      true ->
        nil
    end
  end

  defp clear_all_caches do
    case Application.get_env(:claude_code, :clear_all_caches_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end
end
