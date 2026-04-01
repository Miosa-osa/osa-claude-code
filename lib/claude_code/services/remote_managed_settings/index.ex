defmodule ClaudeCode.Services.RemoteManagedSettings do
  @moduledoc """
  Remote Managed Settings Service.

  Manages fetching, caching, and validation of remote-managed settings for
  enterprise customers. Uses checksum-based HTTP caching (`If-None-Match`) to
  minimise network traffic and provides graceful degradation on failures.

  ## Eligibility

  - Console (API-key) users: always eligible.
  - OAuth (Claude.ai) users: only Enterprise/C4E and Team subscribers.
  - Returns empty settings for users without managed settings (the API returns
    204/404 for ineligible orgs — one round-trip cost, nothing else changes).

  ## Lifecycle

  1. Call `initialize_loading_promise/0` early (e.g. in `init.ex`) so
     downstream systems can await the first fetch.
  2. Call `load_remote_managed_settings/0` during CLI initialisation. This
     resolves the loading promise and starts hourly background polling.
  3. Call `wait_for_remote_managed_settings_to_load/0` from any code that
     must not run before the first fetch completes.
  4. Call `refresh_remote_managed_settings/0` after login/logout to invalidate
     caches and re-fetch.
  5. Call `clear_remote_managed_settings_cache/0` to wipe all state (used
     during logout).

  ## Polling

  Background polling runs every hour (configurable via
  `Application.get_env(:claude_code, :remote_settings_polling_interval_ms)`).
  Polling is started automatically by `load_remote_managed_settings/0` and
  stopped by `clear_remote_managed_settings_cache/0` / `stop_background_polling/0`.

  ## Extension points

  External dependencies are injected through `Application.get_env/2`:

  - `:remote_settings_http_get_fn` — `fun(url, headers, opts) :: {:ok, resp} | {:error, reason}`
  - `:get_oauth_tokens_fn` — `fun() :: map() | nil`
  - `:get_api_key_fn` — `fun() :: String.t() | nil`
  - `:get_user_agent_fn` — `fun() :: String.t()`
  - `:get_base_api_url_fn` — `fun() :: String.t()`
  - `:settings_change_notify_fn` — `fun(:policy_settings) :: :ok`
  - `:reset_settings_cache_fn` — `fun() :: :ok`
  - `:register_cleanup_fn` — `fun(fun()) :: :ok`

  Ported from: src/services/remoteManagedSettings/index.ts
  """

  require Logger

  alias ClaudeCode.Services.RemoteManagedSettings.SecurityCheck
  alias ClaudeCode.Services.RemoteManagedSettings.SyncCache
  alias ClaudeCode.Services.RemoteManagedSettings.SyncCacheState

  # ── Constants ─────────────────────────────────────────────────────────────

  @settings_timeout_ms 10_000
  @default_max_retries 5
  @default_polling_interval_ms 60 * 60 * 1_000

  # ── Loading-promise state (ETS) ─────────────────────────────────────────

  @ets_table :rms_loading_state

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :public, :set])
      :ets.insert(@ets_table, {:loading_pid, nil})
      :ets.insert(@ets_table, {:polling_ref, nil})
    end

    :ok
  end

  defp get_key(key) do
    ensure_table()

    case :ets.lookup(@ets_table, key) do
      [{^key, v}] -> v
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
  Initialize the loading promise so that callers can `await` remote settings
  before they are actually fetched.

  Only takes effect when the user is eligible. Safe to call multiple times —
  subsequent calls are no-ops. Sets a 30-second timeout to prevent deadlocks
  in non-CLI contexts (Agent SDK, tests).
  """
  @spec initialize_loading_promise() :: :ok
  def initialize_loading_promise do
    if get_key(:loading_pid) do
      :ok
    else
      if SyncCache.is_remote_managed_settings_eligible?() do
        parent = self()

        pid =
          spawn(fn ->
            # 30-second timeout guard
            receive do
              :resolved -> :ok
            after
              30_000 ->
                Logger.debug("[RemoteManagedSettings] Loading promise timed out, resolving anyway")
                send(parent, {:rms_loading_done, :timeout})
            end
          end)

        put_key(:loading_pid, pid)
      end

      :ok
    end
  end

  @doc """
  Return `true` when the current user is eligible for remote-managed settings.
  """
  @spec is_eligible_for_remote_managed_settings?() :: boolean()
  def is_eligible_for_remote_managed_settings? do
    SyncCache.is_remote_managed_settings_eligible?()
  end

  @doc """
  Block until the initial remote-settings fetch completes.

  Returns immediately when the user is not eligible, when loading has already
  completed, or when loading was never started.

  This is implemented as a simple polling wait for the loading process
  (not a true promise, but achieves the same cooperative blocking behaviour
  in Elixir contexts that need it).
  """
  @spec wait_for_remote_managed_settings_to_load() :: :ok
  def wait_for_remote_managed_settings_to_load do
    case get_key(:loading_pid) do
      nil ->
        :ok

      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          # Wait up to 35 seconds (timeout guard adds 5s buffer)
          ref = Process.monitor(pid)

          receive do
            {:DOWN, ^ref, :process, ^pid, _} -> :ok
          after
            35_000 -> :ok
          end
        else
          :ok
        end
    end
  end

  @doc """
  Load remote settings during CLI initialisation.

  - Resolves cached settings immediately (unblocks waiters without network).
  - Fetches fresh settings from the API with retry logic.
  - Starts hourly background polling.
  - Notifies the settings change detector so hot-reload fires.
  """
  @spec load_remote_managed_settings() :: :ok
  def load_remote_managed_settings do
    if SyncCache.is_remote_managed_settings_eligible?() and is_nil(get_key(:loading_pid)) do
      parent = self()

      pid =
        spawn(fn ->
          receive do
            :resolved -> :ok
          after
            30_000 -> :ok
          end

          send(parent, :rms_loading_initialized)
        end)

      put_key(:loading_pid, pid)
    end

    # Cache-first: unblock waiters immediately if we have cached settings
    if SyncCacheState.get_remote_managed_settings_sync_from_cache() do
      resolve_loading_promise()
    end

    # Fetch fresh settings asynchronously
    Task.start(fn ->
      try do
        settings = fetch_and_load_remote_managed_settings()

        if SyncCache.is_remote_managed_settings_eligible?() do
          start_background_polling()
        end

        if not is_nil(settings) do
          notify_settings_change()
        end
      after
        resolve_loading_promise()
      end
    end)

    :ok
  end

  @doc """
  Refresh remote settings after an auth state change (login/logout).

  Clears all caches and re-fetches. Notifies the settings change detector
  regardless of whether new settings were found.
  """
  @spec refresh_remote_managed_settings() :: :ok
  def refresh_remote_managed_settings do
    clear_remote_managed_settings_cache()

    unless SyncCache.is_remote_managed_settings_eligible?() do
      notify_settings_change()
    else
      fetch_and_load_remote_managed_settings()
      Logger.debug("[RemoteManagedSettings] Refreshed after auth change")
      notify_settings_change()
    end

    :ok
  end

  @doc """
  Wipe all remote-settings state: session cache, file, and polling timer.
  """
  @spec clear_remote_managed_settings_cache() :: :ok
  def clear_remote_managed_settings_cache do
    stop_background_polling()
    SyncCache.reset_sync_cache()
    put_key(:loading_pid, nil)

    path = SyncCacheState.get_settings_path()

    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} ->
        Logger.debug("[RemoteManagedSettings] Failed to delete cache file: #{reason}")
    end

    :ok
  end

  @doc """
  Start the hourly background polling loop.

  Idempotent — calling while polling is already active is a no-op.
  """
  @spec start_background_polling() :: :ok
  def start_background_polling do
    if get_key(:polling_ref) do
      :ok
    else
      unless SyncCache.is_remote_managed_settings_eligible?() do
        :ok
      else
        interval = Application.get_env(:claude_code, :remote_settings_polling_interval_ms, @default_polling_interval_ms)
        ref = :timer.apply_repeatedly(interval, __MODULE__, :poll_remote_settings, [])
        put_key(:polling_ref, ref)

        # Register cleanup
        case Application.get_env(:claude_code, :register_cleanup_fn) do
          f when is_function(f, 1) ->
            f.(fn -> stop_background_polling() end)

          _ ->
            :ok
        end

        :ok
      end
    end
  end

  @doc """
  Stop the hourly background polling loop.
  """
  @spec stop_background_polling() :: :ok
  def stop_background_polling do
    case get_key(:polling_ref) do
      nil ->
        :ok

      ref ->
        :timer.cancel(ref)
        put_key(:polling_ref, nil)
        :ok
    end
  end

  @doc """
  Background polling callback — fetches and hot-reloads if settings changed.

  Called by the polling timer; also callable directly for testing.
  """
  @spec poll_remote_settings() :: :ok
  def poll_remote_settings do
    unless SyncCache.is_remote_managed_settings_eligible?() do
      :ok
    else
      prev_cache = SyncCacheState.get_remote_managed_settings_sync_from_cache()
      previous_json = if prev_cache, do: Jason.encode!(prev_cache), else: nil

      try do
        fetch_and_load_remote_managed_settings()
        new_cache = SyncCacheState.get_remote_managed_settings_sync_from_cache()
        new_json = if new_cache, do: Jason.encode!(new_cache), else: nil

        if new_json != previous_json do
          Logger.debug("[RemoteManagedSettings] Changed during background poll")
          notify_settings_change()
        end
      rescue
        _ -> :ok
      end

      :ok
    end
  end

  @doc """
  Compute the SHA-256 checksum of `settings` using the same algorithm as
  the server (Python `json.dumps(settings, sort_keys=True, separators=(",",":"))`).

  Exported for testing to verify cross-language compatibility.
  """
  @spec compute_checksum_from_settings(settings :: map()) :: String.t()
  def compute_checksum_from_settings(settings) when is_map(settings) do
    sorted = sort_keys_deep(settings)
    normalized = Jason.encode!(sorted)
    hash = :crypto.hash(:sha256, normalized) |> Base.encode16(case: :lower)
    "sha256:#{hash}"
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp resolve_loading_promise do
    case get_key(:loading_pid) do
      nil ->
        :ok

      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          send(pid, :resolved)
        end

        put_key(:loading_pid, nil)
        :ok
    end
  end

  defp fetch_and_load_remote_managed_settings do
    unless SyncCache.is_remote_managed_settings_eligible?() do
      nil
    else
      cached_settings = SyncCacheState.get_remote_managed_settings_sync_from_cache()
      cached_checksum = if cached_settings, do: compute_checksum_from_settings(cached_settings)

      result = fetch_with_retry(cached_checksum)

      cond do
        not result.success ->
          if cached_settings do
            Logger.debug("[RemoteManagedSettings] Using stale cache after fetch failure")
            SyncCacheState.set_session_cache(cached_settings)
            cached_settings
          else
            nil
          end

        # 304 Not Modified
        Map.get(result, :settings) == nil and cached_settings ->
          Logger.debug("[RemoteManagedSettings] Cache still valid (304 Not Modified)")
          SyncCacheState.set_session_cache(cached_settings)
          cached_settings

        true ->
          new_settings = Map.get(result, :settings) || %{}
          has_content = map_size(new_settings) > 0

          if has_content do
            security_result =
              SecurityCheck.check_managed_settings_security(cached_settings, new_settings)

            if SecurityCheck.handle_security_check_result(security_result) do
              SyncCacheState.set_session_cache(new_settings)
              save_settings(new_settings)
              Logger.debug("[RemoteManagedSettings] Applied new settings successfully")
              new_settings
            else
              Logger.debug("[RemoteManagedSettings] User rejected new settings, using cached settings")
              cached_settings
            end
          else
            # 404/empty — delete cached file
            SyncCacheState.set_session_cache(new_settings)
            path = SyncCacheState.get_settings_path()

            case File.rm(path) do
              :ok ->
                Logger.debug("[RemoteManagedSettings] Deleted cached file (404 response)")

              {:error, :enoent} ->
                :ok

              {:error, reason} ->
                Logger.debug("[RemoteManagedSettings] Failed to delete cached file: #{reason}")
            end

            new_settings
          end
      end
    end
  end

  defp fetch_with_retry(cached_checksum, attempt \\ 1) do
    result = fetch_remote_managed_settings(cached_checksum)

    cond do
      result.success -> result
      Map.get(result, :skip_retry) -> result
      attempt > @default_max_retries -> result
      true ->
        delay = get_retry_delay(attempt)
        Logger.debug("[RemoteManagedSettings] Retry #{attempt}/#{@default_max_retries} after #{delay}ms")
        :timer.sleep(delay)
        fetch_with_retry(cached_checksum, attempt + 1)
    end
  end

  defp fetch_remote_managed_settings(cached_checksum) do
    try do
      # Refresh OAuth token if needed
      case Application.get_env(:claude_code, :refresh_oauth_token_fn) do
        f when is_function(f, 0) -> f.()
        _ -> :ok
      end

      auth = get_auth_headers()

      if Map.get(auth, :error) do
        %{success: false, error: "Authentication required for remote settings", skip_retry: true}
      else
        endpoint = get_endpoint()
        user_agent = get_user_agent()

        headers =
          Map.merge(auth.headers, %{"User-Agent" => user_agent})
          |> maybe_add_if_none_match(cached_checksum)

        http_get = Application.get_env(:claude_code, :remote_settings_http_get_fn)

        if not is_function(http_get, 3) do
          %{success: false, error: "No HTTP client configured"}
        else
          case http_get.(endpoint, headers, timeout: @settings_timeout_ms) do
            {:ok, %{status: 304}} ->
              Logger.debug("[RemoteManagedSettings] Using cached settings (304)")
              %{success: true, settings: nil, checksum: cached_checksum}

            {:ok, %{status: status}} when status in [204, 404] ->
              Logger.debug("[RemoteManagedSettings] No settings found (#{status})")
              %{success: true, settings: %{}, checksum: nil}

            {:ok, %{status: 200, body: body}} ->
              parse_200_response(body)

            {:ok, %{status: 401}} ->
              %{success: false, error: "Not authorized for remote settings", skip_retry: true}

            {:ok, %{status: 403}} ->
              %{success: false, error: "Not authorized for remote settings", skip_retry: true}

            {:ok, %{status: status}} ->
              %{success: false, error: "Unexpected HTTP status: #{status}"}

            {:error, :timeout} ->
              %{success: false, error: "Remote settings request timeout"}

            {:error, :econnrefused} ->
              %{success: false, error: "Cannot connect to server"}

            {:error, reason} ->
              %{success: false, error: inspect(reason)}
          end
        end
      end
    rescue
      e ->
        Logger.debug("[RemoteManagedSettings] Fetch error: #{Exception.message(e)}")
        %{success: false, error: Exception.message(e)}
    end
  end

  defp parse_200_response(body) do
    raw =
      cond do
        is_map(body) -> {:ok, body}
        is_binary(body) -> Jason.decode(body)
        true -> {:error, :bad_body}
      end

    with {:ok, data} <- raw,
         %{"uuid" => _, "checksum" => checksum, "settings" => settings}
         when is_map(settings) <- data,
         {:ok, validated} <- validate_settings(settings) do
      Logger.debug("[RemoteManagedSettings] Fetched successfully")
      %{success: true, settings: validated, checksum: checksum}
    else
      _ ->
        Logger.debug("[RemoteManagedSettings] Invalid response format")
        %{success: false, error: "Invalid remote settings format"}
    end
  end

  defp validate_settings(settings) when is_map(settings) do
    # Basic structural validation — check known setting keys are sane types
    case Application.get_env(:claude_code, :validate_settings_fn) do
      f when is_function(f, 1) ->
        case f.(settings) do
          {:ok, _} = ok -> ok
          {:error, _} -> {:error, :invalid}
        end

      _ ->
        # No validator configured — accept any map
        {:ok, settings}
    end
  end

  defp save_settings(settings) do
    path = SyncCacheState.get_settings_path()

    try do
      json = Jason.encode!(settings, pretty: true)
      File.write!(path, json)
      Logger.debug("[RemoteManagedSettings] Saved to #{path}")
    rescue
      e ->
        Logger.debug("[RemoteManagedSettings] Failed to save: #{Exception.message(e)}")
    end
  end

  defp get_auth_headers do
    # Try API key first (Console users)
    api_key_fn = Application.get_env(:claude_code, :get_api_key_fn)
    api_key = if is_function(api_key_fn, 0), do: api_key_fn.(), else: nil

    if is_binary(api_key) and byte_size(api_key) > 0 do
      %{headers: %{"x-api-key" => api_key}}
    else
      # Fall back to OAuth (Claude.ai users)
      oauth_fn = Application.get_env(:claude_code, :get_oauth_tokens_fn)
      tokens = if is_function(oauth_fn, 0), do: oauth_fn.(), else: nil

      if tokens && tokens[:access_token] do
        %{
          headers: %{
            "Authorization" => "Bearer #{tokens[:access_token]}",
            "anthropic-beta" => "oauth-2025-04-20"
          }
        }
      else
        %{headers: %{}, error: "No authentication available"}
      end
    end
  end

  defp get_endpoint do
    case Application.get_env(:claude_code, :get_base_api_url_fn) do
      f when is_function(f, 0) ->
        "#{f.()}/api/claude_code/settings"

      _ ->
        base = Application.get_env(:claude_code, :anthropic_base_api_url, "https://api.anthropic.com")
        "#{base}/api/claude_code/settings"
    end
  end

  defp get_user_agent do
    case Application.get_env(:claude_code, :get_user_agent_fn) do
      f when is_function(f, 0) -> f.()
      _ -> "ClaudeCode/Elixir"
    end
  end

  defp maybe_add_if_none_match(headers, nil), do: headers
  defp maybe_add_if_none_match(headers, checksum), do: Map.put(headers, "If-None-Match", ~s("#{checksum}"))

  defp notify_settings_change do
    case Application.get_env(:claude_code, :settings_change_notify_fn) do
      f when is_function(f, 1) -> f.(:policy_settings)
      _ -> :ok
    end
  end

  # Exponential backoff with jitter: ~1s, ~2s, ~4s, ~8s, ~16s
  defp get_retry_delay(attempt) do
    base = :math.pow(2, attempt - 1) * 1000 |> round()
    jitter = :rand.uniform(500)
    min(base + jitter, 30_000)
  end

  defp sort_keys_deep(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.map(fn {k, v} -> {k, sort_keys_deep(v)} end)
    |> Map.new()
  end

  defp sort_keys_deep(list) when is_list(list) do
    Enum.map(list, &sort_keys_deep/1)
  end

  defp sort_keys_deep(value), do: value
end
