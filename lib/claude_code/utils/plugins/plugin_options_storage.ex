defmodule ClaudeCode.Utils.Plugins.PluginOptionsStorage do
  @moduledoc """
  Plugin option storage and substitution.

  Mirrors `plugins/pluginOptionsStorage.ts`.

  Plugins declare user-configurable options in `manifest.userConfig`. At
  enable-time the user is prompted for values. Storage splits by `sensitive`:

  - `sensitive: true` → secure storage (keychain on macOS, `.credentials.json` elsewhere)
  - everything else   → `settings.json` under `pluginConfigs[pluginId].options`

  `load_plugin_options/1` reads and merges both. The substitution helpers are
  also here so hooks/LSP/skills don't all import from MCP-specific code.

  ## Variable substitution

  Plugins can use these placeholders in commands, args, env, and content:

  - `${CLAUDE_PLUGIN_ROOT}` — version-scoped install dir (recreated on update)
  - `${CLAUDE_PLUGIN_DATA}` — persistent data dir (survives updates)
  - `${user_config.KEY}` — saved option value for `KEY`
  """

  require Logger

  alias ClaudeCode.Utils.Settings.Settings
  alias ClaudeCode.Utils.Plugins.PluginDirectories

  # ETS table for the memoized option values
  @cache_table :cc_plugin_options_cache

  # ---------------------------------------------------------------------------
  # Cache setup
  # ---------------------------------------------------------------------------

  defp ensure_cache_table do
    unless :ets.whereis(@cache_table) != :undefined do
      :ets.new(@cache_table, [:named_table, :public, :set])
    end
  end

  # ---------------------------------------------------------------------------
  # Storage ID
  # ---------------------------------------------------------------------------

  @doc """
  Return the canonical storage key for a plugin's options.

  Today this is `plugin.source` — always `"name@marketplace"`. UI code
  that constructs `"\#{name}@\#{marketplace}"` produces the same key.
  """
  @spec get_plugin_storage_id(map()) :: String.t()
  def get_plugin_storage_id(%{source: source}), do: source
  def get_plugin_storage_id(%{"source" => source}), do: source

  # ---------------------------------------------------------------------------
  # Loading options
  # ---------------------------------------------------------------------------

  @doc """
  Load saved option values for a plugin, merging non-sensitive (from settings)
  with sensitive (from secure storage).

  Memoized per plugin ID — cache cleared via `clear_plugin_options_cache/0`
  when settings change or plugins reload.
  """
  @spec load_plugin_options(String.t()) :: map()
  def load_plugin_options(plugin_id) when is_binary(plugin_id) do
    ensure_cache_table()

    case :ets.lookup(@cache_table, plugin_id) do
      [{^plugin_id, values}] ->
        values

      [] ->
        values = do_load_plugin_options(plugin_id)
        :ets.insert(@cache_table, {plugin_id, values})
        values
    end
  end

  defp do_load_plugin_options(plugin_id) do
    settings = Settings.get_settings_deprecated() || %{}

    non_sensitive =
      get_in(settings, ["pluginConfigs", plugin_id, "options"]) ||
        get_in(settings, [:plugin_configs, plugin_id, :options]) ||
        %{}

    # Read from secure storage (keychain / .credentials.json)
    sensitive = read_sensitive_plugin_options(plugin_id)

    # Secure storage wins on collision
    Map.merge(non_sensitive, sensitive)
  end

  defp read_sensitive_plugin_options(plugin_id) do
    if Code.ensure_loaded?(ClaudeCode.Utils.SecureStorage) do
      case ClaudeCode.Utils.SecureStorage.read() do
        {:ok, %{"pluginSecrets" => secrets}} when is_map(secrets) ->
          Map.get(secrets, plugin_id, %{})

        _ ->
          %{}
      end
    else
      %{}
    end
  end

  @doc "Clear the memoized plugin options cache."
  @spec clear_plugin_options_cache() :: :ok
  def clear_plugin_options_cache do
    ensure_cache_table()
    :ets.delete_all_objects(@cache_table)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Saving options
  # ---------------------------------------------------------------------------

  @doc """
  Save option values, splitting by `schema[key].sensitive`.

  Non-sensitive goes to `userSettings` via `settings.json`.
  Sensitive goes to secure storage. Writes are skipped when that category is empty.
  """
  @spec save_plugin_options(String.t(), map(), map()) :: :ok | {:error, String.t()}
  def save_plugin_options(plugin_id, values, schema) when is_binary(plugin_id) do
    {sensitive, non_sensitive} =
      Enum.split_with(Map.to_list(values), fn {key, _} ->
        get_in(schema, [key, "sensitive"]) == true or
          get_in(schema, [key, :sensitive]) == true
      end)

    sensitive = Map.new(sensitive, fn {k, v} -> {k, to_string(v)} end)
    non_sensitive = Map.new(non_sensitive)

    sensitive_keys = MapSet.new(Map.keys(sensitive))
    non_sensitive_keys = MapSet.new(Map.keys(non_sensitive))

    # Write to secure storage first — if it fails, don't touch settings.json
    with :ok <- save_to_secure_storage(plugin_id, sensitive, non_sensitive_keys) do
      # Write non-sensitive to settings, scrubbing any keys now in secure storage
      save_to_settings(plugin_id, non_sensitive, sensitive_keys)
    end
    |> tap(fn _ -> clear_plugin_options_cache() end)
  end

  defp save_to_secure_storage(plugin_id, sensitive, keys_to_scrub_from_secure) do
    if Code.ensure_loaded?(ClaudeCode.Utils.SecureStorage) and
         (map_size(sensitive) > 0 or MapSet.size(keys_to_scrub_from_secure) > 0) do
      case ClaudeCode.Utils.SecureStorage.read() do
        {:ok, existing} ->
          existing_plugin_secrets = get_in(existing, ["pluginSecrets", plugin_id]) || %{}

          # Scrub non-sensitive keys from secure storage
          scrubbed =
            Map.reject(existing_plugin_secrets, fn {k, _} ->
              MapSet.member?(keys_to_scrub_from_secure, k)
            end)

          merged = Map.merge(scrubbed, sensitive)
          new_secrets = Map.put(existing["pluginSecrets"] || %{}, plugin_id, merged)
          new_data = Map.put(existing, "pluginSecrets", new_secrets)

          case ClaudeCode.Utils.SecureStorage.update(new_data) do
            :ok -> :ok
            {:error, msg} ->
              Logger.error("Failed to save sensitive plugin options for #{plugin_id}: #{msg}")
              {:error, "Failed to save sensitive plugin options: #{msg}"}
          end

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  defp save_to_settings(plugin_id, non_sensitive, keys_to_scrub_from_settings) do
    settings = Settings.get_settings_deprecated() || %{}
    existing_options = get_in(settings, ["pluginConfigs", plugin_id, "options"]) || %{}

    # Scrub sensitive keys (now stored in secure storage) from settings
    scrubbed =
      Map.reject(existing_options, fn {k, _} ->
        MapSet.member?(keys_to_scrub_from_settings, k)
      end)

    if map_size(non_sensitive) > 0 or map_size(scrubbed) != map_size(existing_options) do
      merged_options = Map.merge(scrubbed, non_sensitive)

      new_settings = put_in(settings, ["pluginConfigs", plugin_id, "options"], merged_options)

      case Settings.update_settings_for_source(:user_settings, new_settings) do
        :ok -> :ok
        {:ok, _} -> :ok
        {:error, e} when is_exception(e) -> {:error, Exception.message(e)}
        {:error, msg} -> {:error, to_string(msg)}
      end
    else
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Deleting options
  # ---------------------------------------------------------------------------

  @doc """
  Delete all stored option values for a plugin from both settings and secure storage.

  Call when the LAST installation of a plugin is uninstalled.
  Best-effort: failures are logged but do not raise.
  """
  @spec delete_plugin_options(String.t()) :: :ok
  def delete_plugin_options(plugin_id) when is_binary(plugin_id) do
    # Remove from settings.json
    settings = Settings.get_settings_deprecated() || %{}

    if get_in(settings, ["pluginConfigs", plugin_id]) do
      new_plugin_configs =
        Map.put(settings["pluginConfigs"] || %{}, plugin_id, nil)

      new_settings = Map.put(settings, "pluginConfigs", new_plugin_configs)

      case Settings.update_settings_for_source(:user_settings, new_settings) do
        :ok -> :ok
        {:ok, _} -> :ok
        result ->
          Logger.warning("delete_plugin_options: failed to clear settings.pluginConfigs[#{plugin_id}]: #{inspect(result)}")
      end
    end

    # Remove from secure storage
    if Code.ensure_loaded?(ClaudeCode.Utils.SecureStorage) do
      case ClaudeCode.Utils.SecureStorage.read() do
        {:ok, %{"pluginSecrets" => secrets}} when is_map(secrets) ->
          prefix = "#{plugin_id}/"

          surviving =
            Enum.reject(secrets, fn {k, _} ->
              k == plugin_id or String.starts_with?(k, prefix)
            end)

          if length(surviving) != map_size(secrets) do
            new_secrets = if surviving == [], do: nil, else: Map.new(surviving)
            existing = Map.put(%{}, "pluginSecrets", new_secrets)

            case ClaudeCode.Utils.SecureStorage.update(existing) do
              :ok -> :ok
              {:error, msg} ->
                Logger.warning("delete_plugin_options: failed to clear pluginSecrets for #{plugin_id}: #{msg}")
            end
          end

        _ -> :ok
      end
    end

    clear_plugin_options_cache()
    :ok
  end

  # ---------------------------------------------------------------------------
  # Unconfigured options
  # ---------------------------------------------------------------------------

  @doc """
  Return the schema slice for option keys whose saved values don't pass
  validation. Empty result means all options are configured correctly.

  Used by `PluginOptionsFlow` to decide whether to show the configuration
  prompt after enable.
  """
  @spec get_unconfigured_options(map()) :: map()
  def get_unconfigured_options(plugin) when is_map(plugin) do
    manifest = Map.get(plugin, :manifest) || Map.get(plugin, "manifest") || %{}
    manifest_schema = Map.get(manifest, "userConfig") || Map.get(manifest, :user_config) || %{}

    if map_size(manifest_schema) == 0 do
      %{}
    else
      source = Map.get(plugin, :source) || Map.get(plugin, "source")
      plugin_id = if source, do: source, else: Map.get(plugin, :name, "unknown")
      saved = load_plugin_options(plugin_id)

      Enum.reduce(manifest_schema, %{}, fn {key, field_schema}, acc ->
        value = Map.get(saved, key)

        if option_value_valid?(value, field_schema) do
          acc
        else
          Map.put(acc, key, field_schema)
        end
      end)
    end
  end

  defp option_value_valid?(nil, %{"required" => true}), do: false
  defp option_value_valid?(nil, %{required: true}), do: false
  defp option_value_valid?(nil, _schema), do: true
  defp option_value_valid?("", %{"required" => true}), do: false
  defp option_value_valid?("", %{required: true}), do: false
  defp option_value_valid?(_, _), do: true

  # ---------------------------------------------------------------------------
  # Variable substitution
  # ---------------------------------------------------------------------------

  @doc """
  Substitute `${CLAUDE_PLUGIN_ROOT}` and `${CLAUDE_PLUGIN_DATA}` in a string.

  On Windows, normalizes backslashes to forward slashes.
  """
  @spec substitute_plugin_variables(String.t(), map()) :: String.t()
  def substitute_plugin_variables(value, plugin) when is_binary(value) and is_map(plugin) do
    plugin_path = Map.get(plugin, :path) || Map.get(plugin, "path") || ""
    plugin_source = Map.get(plugin, :source) || Map.get(plugin, "source")

    normalize_fn =
      if :os.type() == {:win32, :nt} do
        fn p -> String.replace(p, "\\", "/") end
      else
        & &1
      end

    value
    |> String.replace("${CLAUDE_PLUGIN_ROOT}", normalize_fn.(plugin_path))
    |> then(fn v ->
      if plugin_source do
        data_dir = PluginDirectories.get_plugin_data_dir(plugin_source)
        String.replace(v, "${CLAUDE_PLUGIN_DATA}", normalize_fn.(data_dir))
      else
        v
      end
    end)
  end

  @doc """
  Substitute `${user_config.KEY}` with saved option values.

  Raises on missing keys (plugin authoring bug — should never happen after
  `validateUserConfig` succeeds).
  """
  @spec substitute_user_config_variables(String.t(), map()) :: String.t()
  def substitute_user_config_variables(value, user_config) when is_binary(value) do
    Regex.replace(~r/\$\{user_config\.([^}]+)\}/, value, fn full_match, key ->
      case Map.get(user_config, key) do
        nil ->
          raise "Missing required user configuration value: #{key}. This should have been validated before variable substitution."

        config_value ->
          to_string(config_value)
      end
    end)
  end

  @doc """
  Content-safe variant for skill/agent prose.

  Differences from `substitute_user_config_variables/2`:
  - Sensitive-marked keys substitute to a descriptive placeholder (secrets must
    not appear in model prompts)
  - Unknown keys stay literal (no raise)
  """
  @spec substitute_user_config_in_content(String.t(), map(), map()) :: String.t()
  def substitute_user_config_in_content(content, options, schema) when is_binary(content) do
    Regex.replace(~r/\$\{user_config\.([^}]+)\}/, content, fn full_match, key ->
      is_sensitive =
        get_in(schema, [key, "sensitive"]) == true or
          get_in(schema, [key, :sensitive]) == true

      if is_sensitive do
        "[sensitive option '#{key}' not available in skill content]"
      else
        case Map.get(options, key) do
          nil -> full_match
          value -> to_string(value)
        end
      end
    end)
  end
end
