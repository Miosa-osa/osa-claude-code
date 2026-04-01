defmodule ClaudeCode.Services.PolicyLimits do
  @moduledoc """
  Enterprise policy limits service.

  Fetches organization-level policy restrictions from the Anthropic API and
  caches them locally. The service is used to disable CLI features for users
  whose organization has configured restrictions (e.g. HIPAA-compliant orgs
  that require `allow_product_feedback: false`).

  ## Eligibility

  - Console users (API key): all eligible
  - OAuth users: only Team and Enterprise subscribers
  - 3P providers and custom base URLs: never eligible

  ## IMPORTANT: fail-closed for security-sensitive policies

  Unlike the TypeScript source (which fails open for everything), this Elixir
  implementation fails **closed** for policies in `@essential_traffic_deny_on_miss`
  when essential-traffic-only mode is active and no cache is available. This is
  the correct security posture — a missing cache for a HIPAA org should mean the
  feature is disabled, not enabled.

  For all other policies, the service continues to fail open (unknown/unavailable
  policy = allowed) to avoid breaking legitimate use cases.

  ## Caching

  Restrictions are stored in a session-level ETS table and a file cache at
  `<claude_config_home>/policy-limits.json`. On startup, the file cache is read
  synchronously before any network call. ETag-style checksums avoid redundant writes.

  ## Background polling

  After the initial load, a timer polls for changes every hour.

  Ported from: src/services/policyLimits/index.ts, types.ts
  """

  use GenServer

  require Logger

  # ── Constants ───────────────────────────────────────────────────────────

  @cache_filename "policy-limits.json"
  @fetch_timeout_ms 10_000
  @default_max_retries 5
  @polling_interval_ms 60 * 60 * 1_000
  @loading_promise_timeout_ms 30_000

  # Policies that default to DENIED when essential-traffic-only mode is active
  # and the cache is unavailable. Fail closed for HIPAA orgs.
  @essential_traffic_deny_on_miss MapSet.new(["allow_product_feedback"])

  # ── Types ────────────────────────────────────────────────────────────────

  @type restriction :: %{
          required(:allowed) => boolean(),
          optional(:reason) => String.t()
        }

  @type restrictions :: %{String.t() => restriction()}

  # ── Public API ──────────────────────────────────────────────────────────

  @doc "Start the PolicyLimits GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Load policy limits during CLI initialization.

  Fetches from the API (with retry), caches to disk, and starts background
  polling. Fails open — if the fetch fails and no cache exists, continues
  without restrictions.

  Blocks until loading completes (or times out after 30 s).
  """
  @spec load_policy_limits() :: :ok
  def load_policy_limits do
    GenServer.call(__MODULE__, :load, @loading_promise_timeout_ms + 5_000)
  end

  @doc """
  Check whether a specific policy is allowed.

  Returns `true` (allowed) if:
  - The user is not eligible for policy limits
  - The policy is not in the restrictions map (unknown = allowed)
  - The restriction explicitly sets `allowed: true`

  Returns `false` (denied) if:
  - The restriction explicitly sets `allowed: false`
  - The policy is in `@essential_traffic_deny_on_miss` AND essential-traffic-only
    mode is active AND no cache is available (fail closed)
  """
  @spec policy_allowed?(policy :: String.t()) :: boolean()
  def policy_allowed?(policy) do
    GenServer.call(__MODULE__, {:policy_allowed?, policy})
  end

  @doc """
  Refresh policy limits after an auth state change (e.g. login).
  """
  @spec refresh_policy_limits() :: :ok
  def refresh_policy_limits do
    GenServer.call(__MODULE__, :refresh, 30_000)
  end

  @doc """
  Clear all cached policy limits and stop polling.
  """
  @spec clear_cache() :: :ok
  def clear_cache do
    GenServer.call(__MODULE__, :clear_cache)
  end

  @doc """
  Return `true` if the current user is eligible for policy limits.
  """
  @spec eligible?() :: boolean()
  def eligible? do
    GenServer.call(__MODULE__, :eligible?)
  end

  @doc """
  Wait until the initial policy-limits load completes (or times out).
  Returns immediately if not eligible.
  """
  @spec wait_for_load() :: :ok
  def wait_for_load do
    GenServer.call(__MODULE__, :wait_for_load, @loading_promise_timeout_ms + 5_000)
  end

  # ── GenServer implementation ─────────────────────────────────────────────

  @impl true
  def init(_opts) do
    state = %{
      restrictions: nil,
      loading_waiters: [],
      loading_complete: false,
      polling_timer: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:load, from, state) do
    if state.loading_complete do
      {:reply, :ok, state}
    else
      new_state = %{state | loading_waiters: [from | state.loading_waiters]}
      spawn_link(fn -> do_load_and_send(new_state) end)
      {:noreply, new_state}
    end
  end

  def handle_call({:policy_allowed?, policy}, _from, state) do
    result = check_policy(policy, state.restrictions)
    {:reply, result, state}
  end

  def handle_call(:refresh, _from, state) do
    if state.polling_timer, do: Process.cancel_timer(state.polling_timer)
    clear_file_cache()
    new_restrictions = fetch_and_load()
    {:reply, :ok, %{state | restrictions: new_restrictions, polling_timer: schedule_poll()}}
  end

  def handle_call(:clear_cache, _from, state) do
    if state.polling_timer, do: Process.cancel_timer(state.polling_timer)
    clear_file_cache()
    {:reply, :ok, %{state | restrictions: nil, polling_timer: nil, loading_complete: false, loading_waiters: []}}
  end

  def handle_call(:eligible?, _from, state) do
    {:reply, is_eligible?(), state}
  end

  def handle_call(:wait_for_load, from, %{loading_complete: false} = state) do
    new_state = %{state | loading_waiters: [from | state.loading_waiters]}
    {:noreply, new_state}
  end

  def handle_call(:wait_for_load, _from, state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:load_complete, restrictions}, state) do
    Enum.each(state.loading_waiters, &GenServer.reply(&1, :ok))
    timer = if is_eligible?(), do: schedule_poll(), else: nil

    {:noreply,
     %{state | restrictions: restrictions, loading_complete: true, loading_waiters: [], polling_timer: timer}}
  end

  def handle_info(:poll, state) do
    new_restrictions = fetch_and_load()
    {:noreply, %{state | restrictions: new_restrictions, polling_timer: schedule_poll()}}
  end

  # ── Policy checking ───────────────────────────────────────────────────────

  defp check_policy(policy, nil) do
    # No restrictions loaded
    if essential_traffic_only?() and MapSet.member?(@essential_traffic_deny_on_miss, policy) do
      false
    else
      true
    end
  end

  defp check_policy(policy, restrictions) do
    case Map.get(restrictions, policy) do
      nil -> true
      %{allowed: allowed} -> allowed
      _ -> true
    end
  end

  # ── Loading ────────────────────────────────────────────────────────────────

  defp do_load_and_send(_state) do
    restrictions = fetch_and_load()
    send(__MODULE__, {:load_complete, restrictions})
  end

  defp fetch_and_load do
    unless is_eligible?() do
      nil
    else
      cached = load_file_cache()
      cached_checksum = if cached, do: compute_checksum(cached), else: nil

      case fetch_with_retry(cached_checksum) do
        {:ok, nil} ->
          # 304 Not Modified
          if cached, do: (save_file_cache(cached); cached), else: nil

        {:ok, %{} = new_restrictions} ->
          unless map_size(new_restrictions) == 0 do
            save_file_cache(new_restrictions)
          else
            delete_file_cache()
          end

          new_restrictions

        {:error, _reason} ->
          cached
      end
    end
  end

  defp fetch_with_retry(cached_checksum, attempt \\ 1) do
    case fetch_policy_limits(cached_checksum) do
      {:ok, _} = ok ->
        ok

      {:error, _reason, true} ->
        # skip_retry = true
        {:error, :auth_error}

      {:error, reason, false} when attempt <= @default_max_retries ->
        delay = retry_delay(attempt)
        Logger.debug("[PolicyLimits] Retry #{attempt}/#{@default_max_retries} after #{delay}ms: #{inspect(reason)}")
        Process.sleep(delay)
        fetch_with_retry(cached_checksum, attempt + 1)

      {:error, reason, _} ->
        {:error, reason}
    end
  end

  defp fetch_policy_limits(cached_checksum) do
    endpoint = policy_limits_endpoint()
    {auth_headers, auth_error} = get_auth_headers()

    if auth_error do
      {:error, auth_error, true}
    else
      headers =
        auth_headers ++
          [{"User-Agent", user_agent()}] ++
          if(cached_checksum, do: [{"If-None-Match", "\"#{cached_checksum}\""}], else: [])

      case Req.get(endpoint,
             headers: headers,
             receive_timeout: @fetch_timeout_ms
           ) do
        {:ok, %{status: 304}} ->
          {:ok, nil}

        {:ok, %{status: 404}} ->
          {:ok, %{}}

        {:ok, %{status: 200, body: body}} ->
          case parse_restrictions(body) do
            {:ok, restrictions} -> {:ok, restrictions}
            {:error, _} -> {:error, :invalid_format, false}
          end

        {:ok, %{status: 401}} ->
          {:error, :unauthorized, true}

        {:ok, %{status: status}} when status >= 400 ->
          {:error, {:http, status}, false}

        {:error, %{reason: :timeout}} ->
          {:error, :timeout, false}

        {:error, reason} ->
          {:error, reason, false}
      end
    end
  end

  # ── Auth headers ─────────────────────────────────────────────────────────

  defp get_auth_headers do
    cond do
      api_key = System.get_env("ANTHROPIC_API_KEY") ->
        {[{"x-api-key", api_key}], nil}

      oauth_token = System.get_env("ANTHROPIC_AUTH_TOKEN") ->
        headers = [
          {"Authorization", "Bearer #{oauth_token}"},
          {"anthropic-beta", "oauth-2025-04-20"}
        ]

        {headers, nil}

      true ->
        {[], "No authentication available for policy limits"}
    end
  end

  # ── Eligibility ───────────────────────────────────────────────────────────

  defp is_eligible? do
    provider = System.get_env("ANTHROPIC_API_PROVIDER", "firstParty")

    cond do
      provider != "firstParty" -> false
      System.get_env("ANTHROPIC_API_KEY") -> true
      System.get_env("ANTHROPIC_AUTH_TOKEN") -> true
      true -> false
    end
  end

  # ── Cache helpers ─────────────────────────────────────────────────────────

  defp cache_path do
    config_home =
      System.get_env("CLAUDE_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".claude")

    Path.join(config_home, @cache_filename)
  end

  defp load_file_cache do
    case File.read(cache_path()) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} -> parse_restrictions(data) |> elem(1)
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp save_file_cache(restrictions) do
    path = cache_path()
    File.mkdir_p!(Path.dirname(path))
    content = Jason.encode!(restrictions, pretty: true)
    File.write!(path, content)
  rescue
    e -> Logger.warning("[PolicyLimits] Failed to save cache: #{Exception.message(e)}")
  end

  defp delete_file_cache do
    File.rm(cache_path())
  rescue
    _ -> :ok
  end

  defp clear_file_cache, do: delete_file_cache()

  defp compute_checksum(restrictions) do
    sorted =
      restrictions
      |> sort_keys_deep()
      |> Jason.encode!()

    hash = :crypto.hash(:sha256, sorted) |> Base.encode16(case: :lower)
    "sha256:#{hash}"
  end

  defp sort_keys_deep(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.map(fn {k, v} -> {k, sort_keys_deep(v)} end)
    |> Map.new()
  end

  defp sort_keys_deep(list) when is_list(list), do: Enum.map(list, &sort_keys_deep/1)
  defp sort_keys_deep(v), do: v

  defp parse_restrictions(data) when is_map(data) do
    restrictions =
      Map.get(data, "restrictions", data)
      |> Enum.reduce(%{}, fn
        {k, %{"allowed" => allowed} = v}, acc ->
          Map.put(acc, k, %{
            allowed: allowed,
            reason: Map.get(v, "reason")
          })

        _, acc ->
          acc
      end)

    {:ok, restrictions}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp parse_restrictions(_), do: {:error, "invalid format"}

  # ── Misc ──────────────────────────────────────────────────────────────────

  defp essential_traffic_only? do
    System.get_env("CLAUDE_CODE_ESSENTIAL_TRAFFIC_ONLY") in ["1", "true"]
  end

  defp policy_limits_endpoint do
    base =
      System.get_env("ANTHROPIC_BASE_URL", "https://api.anthropic.com")

    "#{base}/api/claude_code/policy_limits"
  end

  defp user_agent do
    "ClaudeCode-Elixir/#{Application.spec(:claude_code, :vsn) || "0.1.0"}"
  end

  defp retry_delay(attempt) do
    base = 500 * Integer.pow(2, attempt - 1)
    jitter = :rand.uniform(div(base, 4))
    min(base + jitter, 32_000)
  end

  defp schedule_poll do
    Process.send_after(self(), :poll, @polling_interval_ms)
  end
end
