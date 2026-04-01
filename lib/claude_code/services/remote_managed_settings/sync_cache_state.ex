defmodule ClaudeCode.Services.RemoteManagedSettings.SyncCacheState do
  @moduledoc """
  Leaf state module for the remote-managed-settings sync cache.

  Holds the session-level settings cache and the eligibility tri-state.
  This module intentionally imports nothing from auth or settings so it can
  be required by `settings.ts`-equivalent code without creating a circular
  dependency. The heavier `SyncCache` module (which touches auth) re-exports
  everything from here for callers that do not care about the cycle.

  ## Eligibility tri-state

  - `nil` / `:undefined` — not yet determined → return `nil` from cache reads
  - `false`              — ineligible → return `nil`
  - `true`               — eligible → proceed with file and session cache reads

  `SyncCache.is_remote_managed_settings_eligible?/0` computes the value once
  and stores it here via `set_eligibility/1`. Every subsequent read hits the
  cached boolean.

  ## Persistence

  Remote settings are written to `remote-settings.json` in the Claude config
  home directory. On startup the file is read synchronously; thereafter the
  session cache (`session_cache`) is the authoritative source.

  Ported from: src/services/remoteManagedSettings/syncCacheState.ts
  """

  @ets_table :rms_sync_cache_state

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :public, :set])
      :ets.insert(@ets_table, {:session_cache, nil})
      :ets.insert(@ets_table, {:eligible, :undefined})
    end

    :ok
  end

  defp get_key(key) do
    ensure_table()

    case :ets.lookup(@ets_table, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  defp put_key(key, value) do
    ensure_table()
    :ets.insert(@ets_table, {key, value})
    value
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Store `value` as the in-memory session cache.

  Pass `nil` to indicate that no remote settings are available.
  """
  @spec set_session_cache(settings :: map() | nil) :: :ok
  def set_session_cache(value) when is_map(value) or is_nil(value) do
    put_key(:session_cache, value)
    :ok
  end

  @doc """
  Reset both the session cache and the eligibility state.

  Called when auth state changes (login/logout) so that the next
  eligibility check re-evaluates from scratch.
  """
  @spec reset_sync_cache() :: :ok
  def reset_sync_cache do
    put_key(:session_cache, nil)
    put_key(:eligible, :undefined)
    :ok
  end

  @doc """
  Store the resolved eligibility value and return it.

  Must be called by `SyncCache.is_remote_managed_settings_eligible?/0` after
  it determines the result; subsequent reads return the cached boolean.
  """
  @spec set_eligibility(boolean()) :: boolean()
  def set_eligibility(v) when is_boolean(v) do
    put_key(:eligible, v)
    v
  end

  @doc "Return the path to the persistent remote-settings file."
  @spec get_settings_path() :: String.t()
  def get_settings_path do
    config_home = Application.get_env(:claude_code, :claude_config_home_dir, "~/.claude")
    Path.join(config_home, "remote-settings.json")
  end

  @doc """
  Return remote settings from the session cache or file, or `nil`.

  Returns `nil` when eligibility is not yet known or is `false`.
  Populates the session cache from the file on the first successful read and
  resets the merged settings cache (by calling the configured hook) so any
  downstream reads re-merge with this layer visible.
  """
  @spec get_remote_managed_settings_sync_from_cache() :: map() | nil
  def get_remote_managed_settings_sync_from_cache do
    eligible = get_key(:eligible)

    if eligible != true do
      nil
    else
      session_cache = get_key(:session_cache)

      if session_cache do
        session_cache
      else
        case load_settings() do
          nil ->
            nil

          cached_settings ->
            put_key(:session_cache, cached_settings)

            # Notify that the settings cache should be invalidated so the next
            # merged read re-merges with this layer visible (mirrors the
            # resetSettingsCache() call in the TS original).
            case Application.get_env(:claude_code, :reset_settings_cache_fn) do
              f when is_function(f, 0) -> f.()
              _ -> :ok
            end

            cached_settings
        end
      end
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp load_settings do
    path = get_settings_path()

    case File.read(path) do
      {:ok, content} ->
        stripped = String.trim_leading(content, "\uFEFF")

        case Jason.decode(stripped) do
          {:ok, data} when is_map(data) -> data
          _ -> nil
        end

      {:error, _} ->
        nil
    end
  end
end
