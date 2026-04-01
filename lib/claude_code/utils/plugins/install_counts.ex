defmodule ClaudeCode.Utils.Plugins.InstallCounts do
  @moduledoc """
  Plugin install counts data layer.

  Mirrors `plugins/installCounts.ts`.

  Fetches and caches plugin install counts from the official Claude plugins
  statistics repository. The cache is refreshed if older than 24 hours.

  Cache location: `~/.claude/plugins/install-counts-cache.json`
  """

  require Logger

  alias ClaudeCode.Utils.Plugins.FetchTelemetry
  alias ClaudeCode.Utils.Plugins.PluginDirectories

  @cache_version 1
  @cache_filename "install-counts-cache.json"
  @install_counts_url "https://raw.githubusercontent.com/anthropics/claude-plugins-official/refs/heads/stats/stats/plugin-installs.json"
  @cache_ttl_ms 24 * 60 * 60 * 1_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Get plugin install counts as a map.

  Uses cached data if available and less than 24 hours old.
  Returns `nil` on errors so UI can hide counts rather than show misleading zeros.

  Returns a map of plugin ID (`name@marketplace`) to install count, or `nil` if unavailable.
  """
  @spec get_install_counts() :: {:ok, %{String.t() => non_neg_integer()}} | {:ok, nil}
  def get_install_counts do
    case load_install_counts_cache() do
      {:ok, cache} ->
        Logger.debug("Using cached install counts")
        FetchTelemetry.log_plugin_fetch(:install_counts, @install_counts_url, :cache_hit, 0)
        counts = Map.new(cache["counts"], fn e -> {e["plugin"], e["unique_installs"]} end)
        {:ok, counts}

      {:miss, _reason} ->
        fetch_and_cache()
    end
  end

  @doc """
  Format an install count for display.

  - `<1000`: raw number (e.g., `"42"`)
  - `>=1000`: K suffix with 1 decimal (e.g., `"1.2K"`, `"36.2K"`)
  - `>=1000000`: M suffix with 1 decimal (e.g., `"1.2M"`)
  Trailing `.0` is stripped.
  """
  @spec format_install_count(non_neg_integer()) :: String.t()
  def format_install_count(count) when count < 1_000 do
    Integer.to_string(count)
  end

  def format_install_count(count) when count < 1_000_000 do
    k = count / 1_000
    formatted = :erlang.float_to_binary(k, decimals: 1)

    if String.ends_with?(formatted, ".0") do
      String.slice(formatted, 0..-3//1) <> "K"
    else
      formatted <> "K"
    end
  end

  def format_install_count(count) do
    m = count / 1_000_000
    formatted = :erlang.float_to_binary(m, decimals: 1)

    if String.ends_with?(formatted, ".0") do
      String.slice(formatted, 0..-3//1) <> "M"
    else
      formatted <> "M"
    end
  end

  # ---------------------------------------------------------------------------
  # Cache load
  # ---------------------------------------------------------------------------

  defp get_cache_path do
    Path.join(PluginDirectories.get_plugins_directory(), @cache_filename)
  end

  defp load_install_counts_cache do
    cache_path = get_cache_path()

    case File.read(cache_path) do
      {:error, :enoent} ->
        {:miss, :not_found}

      {:error, reason} ->
        Logger.debug("Failed to load install counts cache: #{inspect(reason)}")
        {:miss, reason}

      {:ok, content} ->
        validate_cache(content)
    end
  end

  defp validate_cache(content) do
    case Jason.decode(content) do
      {:error, _} ->
        Logger.debug("Install counts cache has invalid JSON")
        {:miss, :invalid_json}

      {:ok, parsed} ->
        with :ok <- check_structure(parsed),
             :ok <- check_version(parsed),
             :ok <- check_fetched_at(parsed),
             :ok <- check_entries(parsed),
             :ok <- check_staleness(parsed) do
          {:ok, parsed}
        end
    end
  end

  defp check_structure(%{"version" => _, "fetchedAt" => _, "counts" => _}), do: :ok

  defp check_structure(_) do
    Logger.debug("Install counts cache has invalid structure")
    {:miss, :invalid_structure}
  end

  defp check_version(%{"version" => v}) when v == @cache_version, do: :ok

  defp check_version(%{"version" => v}) do
    Logger.debug("Install counts cache version mismatch (got #{v}, expected #{@cache_version})")
    {:miss, :version_mismatch}
  end

  defp check_fetched_at(%{"fetchedAt" => ts}) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, _, _} -> :ok
      _ ->
        Logger.debug("Install counts cache has invalid fetchedAt timestamp")
        {:miss, :invalid_timestamp}
    end
  end

  defp check_fetched_at(_) do
    Logger.debug("Install counts cache has invalid fetchedAt")
    {:miss, :invalid_timestamp}
  end

  defp check_entries(%{"counts" => counts}) when is_list(counts) do
    valid =
      Enum.all?(counts, fn e ->
        is_map(e) and is_binary(e["plugin"]) and is_integer(e["unique_installs"])
      end)

    if valid do
      :ok
    else
      Logger.debug("Install counts cache has malformed entries")
      {:miss, :malformed_entries}
    end
  end

  defp check_entries(_) do
    Logger.debug("Install counts cache has invalid counts structure")
    {:miss, :invalid_counts}
  end

  defp check_staleness(%{"fetchedAt" => ts}) do
    {:ok, dt, _} = DateTime.from_iso8601(ts)
    fetched_at_ms = DateTime.to_unix(dt, :millisecond)
    now_ms = System.system_time(:millisecond)

    if now_ms - fetched_at_ms > @cache_ttl_ms do
      Logger.debug("Install counts cache is stale (>24h old)")
      {:miss, :stale}
    else
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Fetch and cache
  # ---------------------------------------------------------------------------

  defp fetch_and_cache do
    started = System.monotonic_time(:millisecond)

    case fetch_from_github() do
      {:ok, entries} ->
        duration = System.monotonic_time(:millisecond) - started
        FetchTelemetry.log_plugin_fetch(:install_counts, @install_counts_url, :success, duration)

        cache = %{
          "version" => @cache_version,
          "fetchedAt" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "counts" => entries
        }

        save_install_counts_cache(cache)
        counts = Map.new(entries, fn e -> {e["plugin"], e["unique_installs"]} end)
        {:ok, counts}

      {:error, error} ->
        duration = System.monotonic_time(:millisecond) - started
        error_kind = FetchTelemetry.classify_fetch_error(error)

        FetchTelemetry.log_plugin_fetch(
          :install_counts,
          @install_counts_url,
          :failure,
          duration,
          error_kind
        )

        Logger.warning("Failed to fetch install counts: #{inspect(error)}")
        {:ok, nil}
    end
  end

  defp fetch_from_github do
    Logger.debug("Fetching install counts from #{@install_counts_url}")

    case do_http_get(@install_counts_url) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"plugins" => plugins}} when is_list(plugins) ->
            {:ok, plugins}

          {:ok, _} ->
            {:error, "Invalid response format from install counts API"}

          {:error, reason} ->
            {:error, "JSON decode error: #{inspect(reason)}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_http_get(url) do
    if Code.ensure_loaded?(:httpc) do
      url_charlist = String.to_charlist(url)

      case :httpc.request(:get, {url_charlist, []}, [{:timeout, 10_000}], []) do
        {:ok, {{_, 200, _}, _headers, body}} ->
          {:ok, IO.iodata_to_binary(body)}

        {:ok, {{_, status, _}, _, body}} ->
          {:error, "HTTP #{status}: #{IO.iodata_to_binary(body)}"}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, "HTTP client not available"}
    end
  end

  # ---------------------------------------------------------------------------
  # Cache save
  # ---------------------------------------------------------------------------

  defp save_install_counts_cache(cache) do
    cache_path = get_cache_path()
    plugins_dir = PluginDirectories.get_plugins_directory()
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    temp_path = "#{cache_path}.#{suffix}.tmp"

    with :ok <- File.mkdir_p(plugins_dir),
         {:ok, content} <- Jason.encode(cache, pretty: true),
         :ok <- File.write(temp_path, content, [:raw]),
         :ok <- set_permissions(temp_path),
         :ok <- File.rename(temp_path, cache_path) do
      Logger.debug("Install counts cache saved successfully")
      :ok
    else
      {:error, reason} ->
        Logger.warning("Failed to save install counts cache: #{inspect(reason)}")
        File.rm(temp_path)
        :ok
    end
  end

  defp set_permissions(path) do
    case :file.change_mode(path, 0o600) do
      :ok -> :ok
      {:error, _} -> :ok
    end
  end
end
