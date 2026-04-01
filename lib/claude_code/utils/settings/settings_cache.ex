defmodule ClaudeCode.Utils.Settings.SettingsCache do
  @moduledoc """
  Session-level and per-source caches for loaded settings.

  Three distinct caches are managed here:

  1. **Session cache** — the fully-merged `{settings, errors}` result computed by
     `loadSettingsFromDisk`.  Reset whenever any settings file changes.

  2. **Per-source cache** — one entry per `SettingSource` storing the raw settings
     for that source.  Invalidated alongside the session cache.

  3. **Parsed-file cache** — keyed by absolute path.  Deduplicates the disk read
     and JSON parse when multiple sources happen to point at the same file.

  Additionally, the **plugin settings base** (lowest-priority layer injected by the
  plugin loader before the file-source cascade) is stored here.

  All state is held in a named GenServer so it survives ETS owner crashes and can
  be reset atomically from any process.
  """

  use GenServer

  alias ClaudeCode.Utils.Settings.Constants

  @type setting_source :: Constants.setting_source()
  @type settings_json :: map()
  @type validation_error :: map()
  @type settings_with_errors :: %{settings: settings_json(), errors: [validation_error()]}
  @type parsed_file :: %{settings: settings_json() | nil, errors: [validation_error()]}

  # ETS table names
  @session_table :cc_settings_session_cache
  @source_table :cc_settings_source_cache
  @file_table :cc_settings_file_cache
  @plugin_table :cc_settings_plugin_base

  @session_key :session

  # ---------------------------------------------------------------------------
  # Public API — session cache
  # ---------------------------------------------------------------------------

  @doc "Retrieve the cached merged-settings result, or `nil` on miss."
  @spec get_session_settings_cache() :: settings_with_errors() | nil
  def get_session_settings_cache do
    case :ets.lookup(@session_table, @session_key) do
      [{@session_key, value}] -> value
      [] -> nil
    end
  end

  @doc "Store the merged-settings result in the session cache."
  @spec set_session_settings_cache(settings_with_errors()) :: :ok
  def set_session_settings_cache(value) do
    :ets.insert(@session_table, {@session_key, value})
    :ok
  end

  # ---------------------------------------------------------------------------
  # Public API — per-source cache
  # ---------------------------------------------------------------------------

  @doc """
  Retrieve cached settings for `source`.

  Returns:
  * `{:ok, nil}`      — cached negative result (source has no settings)
  * `{:ok, settings}` — cached positive result
  * `:miss`           — not yet cached
  """
  @spec get_cached_settings_for_source(setting_source()) ::
          {:ok, settings_json() | nil} | :miss
  def get_cached_settings_for_source(source) do
    case :ets.lookup(@source_table, source) do
      [{^source, value}] -> {:ok, value}
      [] -> :miss
    end
  end

  @doc "Store settings (or `nil`) for `source` in the per-source cache."
  @spec set_cached_settings_for_source(setting_source(), settings_json() | nil) :: :ok
  def set_cached_settings_for_source(source, value) do
    :ets.insert(@source_table, {source, value})
    :ok
  end

  # ---------------------------------------------------------------------------
  # Public API — parsed-file cache
  # ---------------------------------------------------------------------------

  @doc "Retrieve a previously parsed settings file, or `nil` on miss."
  @spec get_cached_parsed_file(String.t()) :: parsed_file() | nil
  def get_cached_parsed_file(path) do
    case :ets.lookup(@file_table, path) do
      [{^path, value}] -> value
      [] -> nil
    end
  end

  @doc "Store a parsed settings file result under `path`."
  @spec set_cached_parsed_file(String.t(), parsed_file()) :: :ok
  def set_cached_parsed_file(path, value) do
    :ets.insert(@file_table, {path, value})
    :ok
  end

  # ---------------------------------------------------------------------------
  # Public API — plugin settings base
  # ---------------------------------------------------------------------------

  @doc "Return the current plugin settings base, or `nil` if unset."
  @spec get_plugin_settings_base() :: map() | nil
  def get_plugin_settings_base do
    case :ets.lookup(@plugin_table, :base) do
      [{:base, value}] -> value
      [] -> nil
    end
  end

  @doc "Set the plugin settings base layer."
  @spec set_plugin_settings_base(map() | nil) :: :ok
  def set_plugin_settings_base(settings) do
    :ets.insert(@plugin_table, {:base, settings})
    :ok
  end

  @doc "Clear the plugin settings base."
  @spec clear_plugin_settings_base() :: :ok
  def clear_plugin_settings_base do
    :ets.delete(@plugin_table, :base)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Public API — reset
  # ---------------------------------------------------------------------------

  @doc """
  Invalidate all three caches atomically.  Called whenever a settings file
  changes on disk or after a programmatic write.
  """
  @spec reset_settings_cache() :: :ok
  def reset_settings_cache do
    :ets.delete_all_objects(@session_table)
    :ets.delete_all_objects(@source_table)
    :ets.delete_all_objects(@file_table)
    :ok
  end

  # ---------------------------------------------------------------------------
  # GenServer lifecycle
  # ---------------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    for table <- [@session_table, @source_table, @file_table, @plugin_table] do
      :ets.new(table, [:named_table, :public, :set])
    end

    {:ok, %{}}
  end
end
