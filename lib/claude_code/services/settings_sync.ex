defmodule ClaudeCode.Services.SettingsSync do
  @moduledoc """
  Settings sync service.

  Syncs user settings and memory files across Claude Code environments via
  the Anthropic API.

  ## Modes

  - **Upload** (`upload_user_settings_in_background/0`) — interactive CLI
    only. Fetches current remote settings, diffs against local, and uploads
    only changed entries (incremental). Called from startup, fire-and-forget.

  - **Download** (`download_user_settings/0`) — CCR (headless) mode.
    Downloads remote settings to local files before plugin installation.
    The first call starts the fetch; subsequent calls join the same promise
    so the startup fetch and the plugin-install await share one HTTP request.

  - **Force redownload** (`redownload_user_settings/0`) — called by
    `/reload-plugins` in CCR to pick up mid-session settings changes from
    the user's local CLI. No retries; one attempt + fail-open.

  ## Sync keys

  | Key | File |
  |-----|------|
  | `"user_settings"` | `~/.claude/settings.json` |
  | `"user_memory"` | `~/.claude/CLAUDE.md` |
  | `"project_settings:<repo_hash>"` | `.claude/settings.local.json` |
  | `"project_memory:<repo_hash>"` | `.claude/CLAUDE.local.md` |

  ## Eligibility

  Requires first-party OAuth with the `user:inference` scope. CCR's
  file-descriptor token only carries `user:inference`, so `user:profile`
  is not required here.

  Ported from: src/services/settingsSync/index.ts
  """

  use Agent

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Constants ─────────────────────────────────────────────────────────────

  @settings_sync_timeout_ms 10_000
  @default_max_retries 3
  @max_file_size_bytes 500 * 1024

  # ── Sync keys ─────────────────────────────────────────────────────────────

  @sync_key_user_settings "user_settings"
  @sync_key_user_memory "user_memory"

  def sync_key_user_settings, do: @sync_key_user_settings
  def sync_key_user_memory, do: @sync_key_user_memory
  def sync_key_project_settings(project_id), do: "project_settings:#{project_id}"
  def sync_key_project_memory(project_id), do: "project_memory:#{project_id}"

  # ── Types ─────────────────────────────────────────────────────────────────

  @type entries :: %{String.t() => String.t()}

  @type fetch_result ::
          {:ok, %{entries: entries()}}
          | {:ok, :empty}
          | {:error, String.t(), skip_retry: boolean()}
          | {:error, String.t()}

  @type upload_result ::
          {:ok, %{checksum: String.t() | nil, last_modified: String.t() | nil}}
          | {:error, String.t()}

  # ── Module-level download promise (Agent) ─────────────────────────────────

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{download_promise: nil} end, name: __MODULE__)
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Upload local settings to remote in the background (interactive CLI only).

  Skips if:
  - Feature flag `upload_user_settings` is disabled
  - Not interactive
  - Not using OAuth
  - Remote settings are already up-to-date

  Fails-open — unexpected errors are logged but do not block startup.
  """
  @spec upload_user_settings_in_background() :: :ok
  def upload_user_settings_in_background do
    Task.start(fn ->
      try do
        unless should_upload?() do
          Logger.debug("[SettingsSync] Upload skipped (ineligible)")
          Analytics.log_event("tengu_settings_sync_upload_skipped_ineligible", %{})
          :ok
        else
          Logger.debug("[SettingsSync] Upload starting")

          case fetch_user_settings(@default_max_retries) do
            {:error, _} ->
              Analytics.log_event("tengu_settings_sync_upload_fetch_failed", %{})
              :ok

            {:ok, result} ->
              remote_entries = fetch_result_entries(result)
              project_id = get_repo_remote_hash()
              local_entries = build_entries_from_local_files(project_id)

              changed =
                Enum.filter(local_entries, fn {k, v} ->
                  Map.get(remote_entries, k) != v
                end)
                |> Map.new()

              entry_count = map_size(changed)

              if entry_count == 0 do
                Logger.debug("[SettingsSync] No changed entries to upload")
                Analytics.log_event("tengu_settings_sync_upload_skipped", %{})
              else
                case upload_user_settings(changed) do
                  {:ok, _} ->
                    Logger.debug("[SettingsSync] Upload succeeded (#{entry_count} entries)")
                    Analytics.log_event("tengu_settings_sync_upload_success", %{entry_count: entry_count})

                  {:error, _} ->
                    Analytics.log_event("tengu_settings_sync_upload_failed", %{entry_count: entry_count})
                end
              end
          end
        end
      rescue
        e ->
          Logger.error("[SettingsSync] Unexpected upload error: #{Exception.message(e)}")
          :ok
      end
    end)

    :ok
  end

  @doc """
  Download settings from remote (CCR mode).

  The first call starts the fetch; subsequent calls join the same Task and
  share the result. Returns `true` if settings were applied.
  """
  @spec download_user_settings() :: boolean()
  def download_user_settings do
    task =
      Agent.get_and_update(__MODULE__, fn state ->
        case state.download_promise do
          nil ->
            # Use async_nolink so a task crash does not take down the Agent.
            task =
              Task.Supervisor.async_nolink(ClaudeCode.Tasks.Supervisor, fn ->
                do_download_user_settings(@default_max_retries)
              end)

            {task, %{state | download_promise: task}}

          existing ->
            {existing, state}
        end
      end)

    case Task.yield(task, 60_000) || Task.shutdown(task) do
      {:ok, result} -> result
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc """
  Force a fresh download, bypassing the cached startup promise.

  Called by `/reload-plugins` in CCR. No retries — one attempt + fail-open.
  The caller is responsible for notifying the settings change detector.
  """
  @spec redownload_user_settings() :: boolean()
  def redownload_user_settings do
    # Use async_nolink so a task crash does not take down the Agent.
    task =
      Task.Supervisor.async_nolink(ClaudeCode.Tasks.Supervisor, fn ->
        do_download_user_settings(0)
      end)

    Agent.update(__MODULE__, fn state ->
      %{state | download_promise: task}
    end)

    case Task.yield(task, 60_000) || Task.shutdown(task) do
      {:ok, result} -> result
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc """
  Reset the cached download promise. For testing only.
  """
  @spec reset_download_promise_for_testing() :: :ok
  def reset_download_promise_for_testing do
    Agent.update(__MODULE__, fn state -> %{state | download_promise: nil} end)
  end

  # ── Private — download ─────────────────────────────────────────────────────

  defp do_download_user_settings(max_retries) do
    unless should_download?() do
      Logger.debug("[SettingsSync] Download skipped")
      Analytics.log_event("tengu_settings_sync_download_skipped", %{})
      false
    else
      try do
        Logger.debug("[SettingsSync] Download starting")

        case fetch_user_settings(max_retries) do
          {:error, _} ->
            Analytics.log_event("tengu_settings_sync_download_fetch_failed", %{})
            false

          {:ok, :empty} ->
            Analytics.log_event("tengu_settings_sync_download_empty", %{})
            false

          {:ok, %{entries: entries}} ->
            project_id = get_repo_remote_hash()
            entry_count = map_size(entries)
            Logger.debug("[SettingsSync] Download applying #{entry_count} entries")
            apply_remote_entries_to_local(entries, project_id)
            Analytics.log_event("tengu_settings_sync_download_success", %{entry_count: entry_count})
            true
        end
      rescue
        e ->
          Logger.error("[SettingsSync] Download error: #{Exception.message(e)}")
          Analytics.log_event("tengu_settings_sync_download_error", %{})
          false
      end
    end
  end

  # ── Private — fetch ────────────────────────────────────────────────────────

  defp fetch_user_settings(max_retries) do
    fetch_user_settings_with_retry(max_retries, 1, nil)
  end

  defp fetch_user_settings_with_retry(max_retries, attempt, _last) when attempt > max_retries + 1 do
    {:error, "Max retries exceeded"}
  end

  defp fetch_user_settings_with_retry(max_retries, attempt, _last) do
    case fetch_user_settings_once() do
      {:ok, _} = ok ->
        ok

      {:error, _msg, skip_retry: true} = err ->
        err

      {:error, msg} = _err when attempt > max_retries ->
        {:error, msg}

      {:error, _msg} ->
        delay = retry_delay(attempt)
        Logger.debug("[SettingsSync] Retry #{attempt}/#{max_retries} after #{delay}ms")
        Process.sleep(delay)
        fetch_user_settings_with_retry(max_retries, attempt + 1, nil)
    end
  end

  defp fetch_user_settings_once do
    try do
      refresh_oauth_if_needed()

      case get_auth_headers() do
        {:error, reason} ->
          {:error, reason, skip_retry: true}

        {:ok, auth_headers} ->
          headers =
            auth_headers ++
              [
                {"User-Agent", user_agent()},
                {"Content-Type", "application/json"}
              ]

          endpoint = get_settings_sync_endpoint()

          case Req.get(endpoint, headers: headers, receive_timeout: @settings_sync_timeout_ms) do
            {:ok, %{status: 404}} ->
              {:ok, :empty}

            {:ok, %{status: 200, body: body}} ->
              case parse_settings_response(body) do
                {:ok, data} -> {:ok, data}
                {:error, _} -> {:error, "Invalid settings sync response format"}
              end

            {:ok, %{status: 401}} ->
              {:error, "Not authorized for settings sync", skip_retry: true}

            {:ok, %{status: status}} when status >= 400 ->
              {:error, "HTTP #{status} from settings sync"}

            {:error, %{reason: :timeout}} ->
              {:error, "Settings sync request timeout"}

            {:error, reason} ->
              {:error, inspect(reason)}
          end
      end
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  # ── Private — upload ───────────────────────────────────────────────────────

  defp upload_user_settings(entries) do
    try do
      refresh_oauth_if_needed()

      case get_auth_headers() do
        {:error, reason} ->
          {:error, reason}

        {:ok, auth_headers} ->
          headers =
            auth_headers ++
              [
                {"User-Agent", user_agent()},
                {"Content-Type", "application/json"}
              ]

          endpoint = get_settings_sync_endpoint()
          body = Jason.encode!(%{entries: entries})

          case Req.put(endpoint,
                 headers: headers,
                 body: body,
                 receive_timeout: @settings_sync_timeout_ms
               ) do
            {:ok, %{status: status, body: resp_body}} when status in 200..299 ->
              checksum = (is_map(resp_body) && resp_body["checksum"]) || nil
              last_modified = (is_map(resp_body) && resp_body["lastModified"]) || nil
              {:ok, %{checksum: checksum, last_modified: last_modified}}

            {:ok, %{status: status}} ->
              {:error, "Upload failed with HTTP #{status}"}

            {:error, reason} ->
              {:error, inspect(reason)}
          end
      end
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  # ── Private — local file I/O ───────────────────────────────────────────────

  defp build_entries_from_local_files(project_id) do
    entries = %{}

    entries =
      case read_file_for_sync(user_settings_path()) do
        {:ok, content} -> Map.put(entries, @sync_key_user_settings, content)
        _ -> entries
      end

    entries =
      case read_file_for_sync(user_memory_path()) do
        {:ok, content} -> Map.put(entries, @sync_key_user_memory, content)
        _ -> entries
      end

    if project_id do
      entries =
        case read_file_for_sync(local_settings_path()) do
          {:ok, content} -> Map.put(entries, sync_key_project_settings(project_id), content)
          _ -> entries
        end

      case read_file_for_sync(local_memory_path()) do
        {:ok, content} -> Map.put(entries, sync_key_project_memory(project_id), content)
        _ -> entries
      end
    else
      entries
    end
  end

  defp apply_remote_entries_to_local(entries, project_id) do
    settings_written = apply_entry(entries, @sync_key_user_settings, user_settings_path())
    memory_written = apply_entry(entries, @sync_key_user_memory, user_memory_path())

    {settings_written2, memory_written2} =
      if project_id do
        sw = apply_entry(entries, sync_key_project_settings(project_id), local_settings_path())
        mw = apply_entry(entries, sync_key_project_memory(project_id), local_memory_path())
        {sw, mw}
      else
        {false, false}
      end

    if settings_written or settings_written2 do
      reset_settings_cache()
    end

    if memory_written or memory_written2 do
      clear_memory_file_caches()
    end

    :ok
  end

  defp apply_entry(entries, key, path) do
    case Map.fetch(entries, key) do
      {:ok, content} when is_binary(content) ->
        if byte_size(content) > @max_file_size_bytes do
          Logger.debug("[SettingsSync] Skipping #{key}: exceeds size limit")
          false
        else
          mark_internal_write(path)

          case write_file_for_sync(path, content) do
            :ok -> true
            _ -> false
          end
        end

      _ ->
        false
    end
  end

  defp read_file_for_sync(path) do
    with {:ok, %{size: size}} <- File.stat(path),
         true <- size <= @max_file_size_bytes,
         {:ok, content} <- File.read(path),
         false <- String.match?(content, ~r/^\s*$/) do
      {:ok, content}
    else
      _ -> {:error, :skip}
    end
  end

  defp write_file_for_sync(path, content) do
    try do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      :ok
    rescue
      e ->
        Logger.warning("[SettingsSync] Failed to write #{path}: #{Exception.message(e)}")
        {:error, :write_failed}
    end
  end

  # ── Private — auth & eligibility ─────────────────────────────────────────

  defp get_auth_headers do
    case get_oauth_access_token() do
      {:ok, token} ->
        beta_header = Application.get_env(:claude_code, :oauth_beta_header, "oauth-2025-04-20")
        {:ok, [{"Authorization", "Bearer #{token}"}, {"anthropic-beta", beta_header}]}

      :error ->
        {:error, "No OAuth token available"}
    end
  end

  defp get_oauth_access_token do
    case Application.get_env(:claude_code, :get_oauth_tokens_fn) do
      f when is_function(f, 0) ->
        case f.() do
          %{access_token: token} when is_binary(token) -> {:ok, token}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp should_upload? do
    Application.get_env(:claude_code, :upload_user_settings_enabled, false) and
      is_interactive?() and
      using_oauth?()
  end

  defp should_download? do
    Application.get_env(:claude_code, :download_user_settings_enabled, false) and
      using_oauth?()
  end

  defp using_oauth? do
    case Application.get_env(:claude_code, :check_oauth_scopes_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  defp is_interactive? do
    Application.get_env(:claude_code, :is_interactive, true)
  end

  defp refresh_oauth_if_needed do
    case Application.get_env(:claude_code, :refresh_oauth_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  # ── Private — paths ───────────────────────────────────────────────────────

  defp get_settings_sync_endpoint do
    base_url = Application.get_env(:claude_code, :anthropic_base_url, "https://api.anthropic.com")
    "#{base_url}/api/claude_code/user_settings"
  end

  defp user_settings_path do
    case Application.get_env(:claude_code, :user_settings_path_fn) do
      f when is_function(f, 0) -> f.()
      _ -> Path.join(config_home(), "settings.json")
    end
  end

  defp user_memory_path do
    case Application.get_env(:claude_code, :user_memory_path_fn) do
      f when is_function(f, 0) -> f.()
      _ -> Path.join(config_home(), "CLAUDE.md")
    end
  end

  defp local_settings_path do
    case Application.get_env(:claude_code, :local_settings_path_fn) do
      f when is_function(f, 0) -> f.()
      _ -> ".claude/settings.local.json"
    end
  end

  defp local_memory_path do
    case Application.get_env(:claude_code, :local_memory_path_fn) do
      f when is_function(f, 0) -> f.()
      _ -> ".claude/CLAUDE.local.md"
    end
  end

  defp config_home do
    System.get_env("CLAUDE_CONFIG_HOME") || Path.join(System.user_home!(), ".claude")
  end

  defp get_repo_remote_hash do
    case Application.get_env(:claude_code, :get_repo_remote_hash_fn) do
      f when is_function(f, 0) -> f.()
      _ -> nil
    end
  end

  defp user_agent do
    "ClaudeCode-Elixir/#{Application.spec(:claude_code, :vsn) || "0.1.0"}"
  end

  defp parse_settings_response(body) when is_map(body) do
    entries = body["content"]["entries"] || body["entries"] || %{}
    {:ok, %{entries: entries}}
  end

  defp parse_settings_response(_), do: {:error, "Invalid format"}

  defp fetch_result_entries(:empty), do: %{}
  defp fetch_result_entries(%{entries: entries}), do: entries

  defp mark_internal_write(path) do
    case Application.get_env(:claude_code, :mark_internal_write_fn) do
      f when is_function(f, 1) -> f.(path)
      _ -> :ok
    end
  end

  defp reset_settings_cache do
    case Application.get_env(:claude_code, :reset_settings_cache_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp clear_memory_file_caches do
    case Application.get_env(:claude_code, :clear_memory_file_caches_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp retry_delay(attempt) do
    base = 500 * Integer.pow(2, attempt - 1)
    jitter = :rand.uniform(div(base, 4) + 1)
    min(base + jitter, 32_000)
  end
end
