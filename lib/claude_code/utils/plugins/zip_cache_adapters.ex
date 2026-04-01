defmodule ClaudeCode.Utils.Plugins.ZipCacheAdapters do
  @moduledoc """
  Read/write adapters for zip-cache JSON files.

  Mirrors `plugins/zipCacheAdapters.ts`.

  Provides thin wrappers that read and write the canonical JSON blobs
  (`known_marketplaces.json`, `installed_plugins.json`, per-marketplace
  `marketplaces/{name}.json`) from the zip cache directory.

  All writes use `ZipCache.atomic_write_to_zip_cache/2` for safety.
  All reads are best-effort and return the empty default on any error.
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.ZipCache

  # ---------------------------------------------------------------------------
  # Known marketplaces
  # ---------------------------------------------------------------------------

  @doc """
  Read `known_marketplaces.json` from the zip cache.
  Returns an empty map if the file is missing, unreadable, or invalid JSON.
  """
  @spec read_zip_cache_known_marketplaces() :: map()
  def read_zip_cache_known_marketplaces do
    zip_cache_path = ZipCache.get_plugin_zip_cache_path()

    if is_nil(zip_cache_path) do
      %{}
    else
      file_path = Path.join(zip_cache_path, "known_marketplaces.json")

      case File.read(file_path) do
        {:ok, content} ->
          case Jason.decode(content) do
            {:ok, data} when is_map(data) -> data
            _ ->
              Logger.debug("Invalid known_marketplaces.json in zip cache")
              %{}
          end

        {:error, :enoent} ->
          %{}

        {:error, reason} ->
          Logger.debug(
            "Failed to read known_marketplaces.json from zip cache: #{inspect(reason)}"
          )
          %{}
      end
    end
  end

  @doc """
  Write `known_marketplaces.json` to the zip cache atomically.
  No-op if zip cache is not enabled.
  """
  @spec write_zip_cache_known_marketplaces(map()) :: :ok
  def write_zip_cache_known_marketplaces(data) do
    zip_cache_path = ZipCache.get_plugin_zip_cache_path()

    if is_nil(zip_cache_path) do
      :ok
    else
      file_path = Path.join(zip_cache_path, "known_marketplaces.json")

      case Jason.encode(data, pretty: true) do
        {:ok, json} ->
          case ZipCache.atomic_write_to_zip_cache(file_path, json) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.debug(
                "Failed to write known_marketplaces.json to zip cache: #{inspect(reason)}"
              )
              :ok
          end

        {:error, reason} ->
          Logger.debug("Failed to encode known_marketplaces.json: #{inspect(reason)}")
          :ok
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Marketplace JSON
  # ---------------------------------------------------------------------------

  @doc """
  Read and parse a marketplace's JSON from the zip cache.
  Returns the parsed map on success, nil if missing or invalid.
  """
  @spec read_marketplace_json(String.t()) :: map() | nil
  def read_marketplace_json(marketplace_name) do
    zip_cache_path = ZipCache.get_plugin_zip_cache_path()

    if is_nil(zip_cache_path) do
      nil
    else
      rel_path = ZipCache.get_marketplace_json_relative_path(marketplace_name)
      full_path = Path.join(zip_cache_path, rel_path)

      case File.read(full_path) do
        {:ok, content} ->
          case Jason.decode(content) do
            {:ok, data} when is_map(data) ->
              data

            _ ->
              Logger.debug("Invalid marketplace JSON for #{marketplace_name} in zip cache")
              nil
          end

        _ ->
          nil
      end
    end
  end

  @doc """
  Save a marketplace's JSON to the zip cache from its install location.
  Reads `marketplace.json` from the install location and writes it to the cache.
  No-op if zip cache is not enabled or if content cannot be read.
  """
  @spec save_marketplace_json_to_zip_cache(String.t(), String.t()) :: :ok
  def save_marketplace_json_to_zip_cache(marketplace_name, install_location) do
    zip_cache_path = ZipCache.get_plugin_zip_cache_path()

    if is_nil(zip_cache_path) do
      :ok
    else
      case read_marketplace_json_content(install_location) do
        nil ->
          :ok

        content ->
          rel_path = ZipCache.get_marketplace_json_relative_path(marketplace_name)
          full_path = Path.join(zip_cache_path, rel_path)

          case ZipCache.atomic_write_to_zip_cache(full_path, content) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.debug(
                "Failed to save marketplace JSON for #{marketplace_name}: #{inspect(reason)}"
              )
              :ok
          end
      end
    end
  end

  @doc """
  Sync marketplace data to zip cache for offline access.

  Saves marketplace JSONs from known_marketplaces and merges with previously
  cached data so ephemeral containers can access marketplaces without re-cloning.
  """
  @spec sync_marketplaces_to_zip_cache() :: :ok
  def sync_marketplaces_to_zip_cache do
    known_marketplaces = load_known_marketplaces_config_safe()

    # Save marketplace JSONs to zip cache
    for {name, entry} <- known_marketplaces do
      install_location = Map.get(entry, "installLocation") || Map.get(entry, :install_location)

      if install_location do
        try do
          save_marketplace_json_to_zip_cache(name, install_location)
        rescue
          e ->
            Logger.debug("Failed to save marketplace JSON for #{name}: #{Exception.message(e)}")
        end
      end
    end

    # Merge with previously cached data (ephemeral containers lose global config)
    zip_cache_known = read_zip_cache_known_marketplaces()
    merged = Map.merge(zip_cache_known, known_marketplaces)
    write_zip_cache_known_marketplaces(merged)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Read marketplace.json content from a cloned marketplace directory or file.
  # Tries .claude-plugin/marketplace.json, marketplace.json, and the path itself
  # (for URL sources where installLocation IS the marketplace JSON).
  defp read_marketplace_json_content(dir) do
    candidates = [
      Path.join([dir, ".claude-plugin", "marketplace.json"]),
      Path.join(dir, "marketplace.json"),
      dir
    ]

    Enum.find_value(candidates, fn candidate ->
      case File.read(candidate) do
        {:ok, content} -> content
        _ -> nil
      end
    end)
  end

  defp load_known_marketplaces_config_safe do
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.MarketplaceManager) and
         function_exported?(
           ClaudeCode.Utils.Plugins.MarketplaceManager,
           :load_known_marketplaces_config_safe,
           0
         ) do
      case ClaudeCode.Utils.Plugins.MarketplaceManager.load_known_marketplaces_config_safe() do
        map when is_map(map) -> map
        _ -> %{}
      end
    else
      %{}
    end
  end
end
