defmodule ClaudeCode.Utils.Plugins.PluginFlagging do
  @moduledoc """
  Track flagged plugins (delisted or auto-uninstalled).

  Mirrors `plugins/pluginFlagging.ts`.

  Flagged plugins are persisted at `~/.claude/plugins/flagged-plugins.json`.
  Each entry records `pluginId`, `reason`, `flaggedAt`, and optionally
  `seenAt`. Entries expire 48 hours after `seenAt`. The module-level
  `persistent_term` cache avoids re-reading the file on every access.

  ## File format

  ```json
  {
    "flaggedPlugins": [
      {
        "pluginId": "name@marketplace",
        "reason": "delisted",
        "flaggedAt": "2024-01-15T12:00:00.000Z",
        "seenAt": "2024-01-15T12:05:00.000Z"
      }
    ]
  }
  ```
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.PluginDirectories

  @cache_key :cc_flagged_plugins_cache
  @flagged_file "flagged-plugins.json"
  # 48 hours in milliseconds
  @seen_expiry_ms 48 * 60 * 60 * 1_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Load flagged plugins from disk (if not already cached) and return the list.
  Entries whose `seenAt` timestamp is older than 48h are dropped automatically.
  """
  @spec load_flagged_plugins() :: [map()]
  def load_flagged_plugins do
    case :persistent_term.get(@cache_key, :miss) do
      :miss ->
        flagged = do_load_flagged_plugins()
        :persistent_term.put(@cache_key, flagged)
        flagged

      flagged ->
        flagged
    end
  end

  @doc """
  Return currently-cached flagged plugins (loads from disk if not yet cached).
  """
  @spec get_flagged_plugins() :: [map()]
  def get_flagged_plugins do
    load_flagged_plugins()
  end

  @doc """
  Record a plugin as flagged. Idempotent if already present.
  """
  @spec add_flagged_plugin(String.t(), String.t()) :: :ok
  def add_flagged_plugin(plugin_id, reason \\ "delisted") do
    current = load_flagged_plugins()

    unless Enum.any?(current, &(&1["pluginId"] == plugin_id)) do
      entry = %{
        "pluginId" => plugin_id,
        "reason" => reason,
        "flaggedAt" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      updated = current ++ [entry]
      save_flagged_plugins(updated)
    end

    :ok
  end

  @doc """
  Mark the given plugin IDs as seen (updates `seenAt` to now).
  Only updates entries that exist and lack a `seenAt` timestamp.
  """
  @spec mark_flagged_plugins_seen([String.t()]) :: :ok
  def mark_flagged_plugins_seen(plugin_ids) do
    current = load_flagged_plugins()
    id_set = MapSet.new(plugin_ids)

    updated =
      Enum.map(current, fn entry ->
        if MapSet.member?(id_set, entry["pluginId"]) and is_nil(entry["seenAt"]) do
          Map.put(entry, "seenAt", DateTime.utc_now() |> DateTime.to_iso8601())
        else
          entry
        end
      end)

    save_flagged_plugins(updated)
  end

  @doc """
  Remove a plugin from the flagged list.
  """
  @spec remove_flagged_plugin(String.t()) :: :ok
  def remove_flagged_plugin(plugin_id) do
    current = load_flagged_plugins()
    updated = Enum.reject(current, &(&1["pluginId"] == plugin_id))
    save_flagged_plugins(updated)
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp flagged_plugins_path do
    plugins_dir = PluginDirectories.get_plugins_directory()
    Path.join(plugins_dir, @flagged_file)
  end

  defp do_load_flagged_plugins do
    path = flagged_plugins_path()
    now_ms = System.system_time(:millisecond)

    case File.read(path) do
      {:error, :enoent} ->
        []

      {:error, reason} ->
        Logger.debug("Failed to read flagged plugins file: #{inspect(reason)}")
        []

      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"flaggedPlugins" => list}} when is_list(list) ->
            # Drop expired entries (seenAt > 48h ago)
            Enum.filter(list, fn entry ->
              case entry["seenAt"] do
                nil ->
                  true

                seen_at_str ->
                  case DateTime.from_iso8601(seen_at_str) do
                    {:ok, seen_at, _} ->
                      seen_ms = DateTime.to_unix(seen_at, :millisecond)
                      now_ms - seen_ms < @seen_expiry_ms

                    _ ->
                      true
                  end
              end
            end)

          _ ->
            []
        end
    end
  end

  defp save_flagged_plugins(flagged) do
    :persistent_term.put(@cache_key, flagged)

    path = flagged_plugins_path()
    dir = Path.dirname(path)

    with :ok <- File.mkdir_p(dir) do
      data = %{"flaggedPlugins" => flagged}

      case Jason.encode(data, pretty: true) do
        {:ok, json} ->
          write_atomic(path, json)

        {:error, reason} ->
          Logger.debug("Failed to encode flagged plugins: #{inspect(reason)}")
      end
    end

    :ok
  end

  defp write_atomic(path, content) do
    dir = Path.dirname(path)
    rand = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    tmp_path = Path.join(dir, ".flagged-plugins.tmp.#{rand}")

    with :ok <- File.write(tmp_path, content),
         :ok <- File.rename(tmp_path, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp_path)
        Logger.debug("Failed to save flagged plugins: #{inspect(reason)}")
    end
  end
end
