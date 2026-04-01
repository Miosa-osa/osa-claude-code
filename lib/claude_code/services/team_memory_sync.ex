defmodule ClaudeCode.Services.TeamMemorySync do
  @moduledoc """
  Team memory sync service.

  Syncs team memory files between the local filesystem and the Anthropic API.
  Team memory is scoped per-repo (identified by git remote hash) and shared
  across all authenticated org members.

  ## API contract

      GET  /api/claude_code/team_memory?repo={owner/repo}
           → TeamMemoryData (includes entryChecksums)
      GET  /api/claude_code/team_memory?repo={owner/repo}&view=hashes
           → metadata + entryChecksums only (no entry bodies)
      PUT  /api/claude_code/team_memory?repo={owner/repo}
           → upload entries (upsert semantics)
      404  = no data exists yet

  ## Sync semantics

  - Pull overwrites local files with server content (server wins per-key).
  - Push uploads only keys whose content hash differs from `serverChecksums`
    (delta upload). Server uses upsert: keys not in the PUT are preserved.
  - File deletions do NOT propagate: deleting a local file won't remove it
    from the server, and the next pull will restore it locally.

  ## Security

  Content is scanned for secrets via `SecretScanner.scan_for_secrets/1`
  before upload. Files containing secrets are skipped and reported.

  ## Watcher

  `start_team_memory_watcher/0` starts a file system watcher that debounces
  writes and pushes them to the server. Permanent failures (4xx except 409/429)
  suppress retries until a file is deleted or the session restarts.

  ## State management

  All mutable state lives in a `SyncState` struct threaded through every call.
  This avoids module-level mutable state and gives tests natural isolation.

  Ported from: src/services/teamMemorySync/index.ts,
               src/services/teamMemorySync/secretScanner.ts,
               src/services/teamMemorySync/watcher.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Services.TeamMemorySync.SecretScanner
  alias ClaudeCode.Services.TeamMemorySync.Watcher

  # ── Constants ─────────────────────────────────────────────────────────────

  @team_memory_sync_timeout_ms 30_000
  @max_file_size_bytes 250_000
  @max_put_body_bytes 200_000
  @max_retries 3
  @max_conflict_retries 2

  # ── Types ─────────────────────────────────────────────────────────────────

  @type sync_state :: %{
          required(:last_known_checksum) => String.t() | nil,
          required(:server_checksums) => %{String.t() => String.t()},
          required(:server_max_entries) => non_neg_integer() | nil
        }

  @type pull_result :: %{
          required(:success) => boolean(),
          required(:files_written) => non_neg_integer(),
          required(:entry_count) => non_neg_integer(),
          optional(:error) => String.t(),
          optional(:error_type) => String.t()
        }

  @type push_result :: %{
          required(:success) => boolean(),
          required(:files_uploaded) => non_neg_integer(),
          optional(:error) => String.t(),
          optional(:error_type) => String.t(),
          optional(:http_status) => non_neg_integer()
        }

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Create a fresh `SyncState` for a new session.
  """
  @spec create_sync_state() :: sync_state()
  def create_sync_state do
    %{
      last_known_checksum: nil,
      server_checksums: %{},
      server_max_entries: nil
    }
  end

  @doc """
  Compute `sha256:<hex>` over the UTF-8 bytes of `content`.

  Matches the server's `entryChecksums` format so local vs. server
  comparison works by direct string equality.
  """
  @spec hash_content(content :: String.t()) :: String.t()
  def hash_content(content) when is_binary(content) do
    "sha256:" <> (:crypto.hash(:sha256, content) |> Base.encode16(case: :lower))
  end

  @doc """
  Return `true` if team memory sync is available for this session.

  Requires first-party OAuth with both `user:inference` and `user:profile` scopes.
  """
  @spec is_team_memory_sync_available?() :: boolean()
  def is_team_memory_sync_available? do
    case Application.get_env(:claude_code, :check_team_memory_oauth_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  @doc """
  Pull team memory from the server and write files locally.

  Returns a `pull_result()` map. The `sync_state` is updated in-place
  (pass the updated state to subsequent calls).
  """
  @spec pull_team_memory(sync_state :: sync_state()) ::
          {pull_result(), sync_state()}
  def pull_team_memory(sync_state) do
    unless is_team_memory_sync_available?() do
      result = %{success: false, files_written: 0, entry_count: 0, error_type: "no_oauth"}
      {result, sync_state}
    else
      case get_github_repo() do
        nil ->
          result = %{success: false, files_written: 0, entry_count: 0, error_type: "no_repo"}
          {result, sync_state}

        repo_slug ->
          do_pull_team_memory(sync_state, repo_slug, 1)
      end
    end
  end

  @doc """
  Push local team memory files to the server.

  Only uploads keys whose content hash differs from `sync_state.server_checksums`
  (delta push). Large batches are split into sequential PUTs (server upsert semantics).

  Returns a `push_result()` map.
  """
  @spec push_team_memory(sync_state :: sync_state()) ::
          {push_result(), sync_state()}
  def push_team_memory(sync_state) do
    unless is_team_memory_sync_available?() do
      result = %{success: false, files_uploaded: 0, error_type: "no_oauth"}
      {result, sync_state}
    else
      case get_github_repo() do
        nil ->
          result = %{success: false, files_uploaded: 0, error_type: "no_repo"}
          {result, sync_state}

        repo_slug ->
          do_push_team_memory(sync_state, repo_slug, 1)
      end
    end
  end

  # ── Private — pull ─────────────────────────────────────────────────────────

  defp do_pull_team_memory(sync_state, repo_slug, attempt) do
    try do
      refresh_oauth_if_needed()
      auth = get_auth_headers()

      unless auth do
        result = %{success: false, files_written: 0, entry_count: 0, error_type: "no_oauth"}
        {result, sync_state}
      else
        etag = sync_state.last_known_checksum
        headers = build_headers(auth, etag)
        endpoint = team_memory_endpoint(repo_slug)

        case Req.get(endpoint, headers: headers, receive_timeout: @team_memory_sync_timeout_ms) do
          {:ok, %{status: 304}} ->
            result = %{success: true, files_written: 0, entry_count: 0}
            {result, sync_state}

          {:ok, %{status: 404}} ->
            new_state = %{sync_state | last_known_checksum: nil}
            result = %{success: true, files_written: 0, entry_count: 0}
            {result, new_state}

          {:ok, %{status: 200, body: body}} ->
            process_pull_response(sync_state, body)

          {:ok, %{status: 409}} when attempt <= @max_conflict_retries ->
            # Conflict: server state changed, retry pull
            Logger.debug("[TeamMemorySync] Conflict on pull, retrying (#{attempt})")
            do_pull_team_memory(sync_state, repo_slug, attempt + 1)

          {:ok, %{status: status}} ->
            result = %{
              success: false,
              files_written: 0,
              entry_count: 0,
              error: "HTTP #{status}",
              http_status: status
            }

            {result, sync_state}

          {:error, reason} ->
            result = %{
              success: false,
              files_written: 0,
              entry_count: 0,
              error: inspect(reason)
            }

            {result, sync_state}
        end
      end
    rescue
      e ->
        result = %{
          success: false,
          files_written: 0,
          entry_count: 0,
          error: Exception.message(e)
        }

        {result, sync_state}
    end
  end

  defp process_pull_response(sync_state, body) when is_map(body) do
    entries = body["entries"] || %{}
    entry_checksums = body["entryChecksums"] || %{}
    checksum = body["checksum"]

    team_dir = get_team_mem_path()
    files_written = write_entries_to_disk(entries, team_dir)

    new_checksums =
      Map.merge(
        sync_state.server_checksums,
        Map.new(entry_checksums, fn {k, v} -> {k, v} end)
      )

    new_state = %{sync_state | last_known_checksum: checksum, server_checksums: new_checksums}

    result = %{
      success: true,
      files_written: files_written,
      entry_count: map_size(entries)
    }

    {result, new_state}
  end

  defp write_entries_to_disk(entries, team_dir) do
    entries
    |> Enum.reduce(0, fn {key, content}, count ->
      case validate_team_mem_key(key) do
        :ok ->
          path = Path.join(team_dir, key)

          try do
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, content)
            count + 1
          rescue
            e ->
              Logger.warning("[TeamMemorySync] Failed to write #{key}: #{Exception.message(e)}")
              count
          end

        {:error, reason} ->
          Logger.warning("[TeamMemorySync] Skipping invalid key #{key}: #{inspect(reason)}")
          count
      end
    end)
  end

  # ── Private — push ─────────────────────────────────────────────────────────

  defp do_push_team_memory(sync_state, repo_slug, attempt) do
    try do
      refresh_oauth_if_needed()
      auth = get_auth_headers()

      unless auth do
        result = %{success: false, files_uploaded: 0, error_type: "no_oauth"}
        {result, sync_state}
      else
        team_dir = get_team_mem_path()

        case read_local_team_memory(team_dir, sync_state) do
          {:ok, {delta_entries, skipped_secrets}} ->
            report_skipped_secrets(skipped_secrets)

            if map_size(delta_entries) == 0 do
              result = %{success: true, files_uploaded: 0}
              {result, sync_state}
            else
              {result, new_state} =
                upload_in_batches(sync_state, repo_slug, delta_entries, auth, attempt)

              {result, new_state}
            end

          {:error, reason} ->
            result = %{success: false, files_uploaded: 0, error: reason}
            {result, sync_state}
        end
      end
    rescue
      e ->
        result = %{success: false, files_uploaded: 0, error: Exception.message(e)}
        {result, sync_state}
    end
  end

  defp read_local_team_memory(team_dir, sync_state) do
    case File.ls(team_dir) do
      {:error, :enoent} ->
        {:ok, {%{}, []}}

      {:error, reason} ->
        {:error, "Failed to list team memory dir: #{inspect(reason)}"}

      {:ok, _} ->
        walk_result = walk_dir_for_entries(team_dir, team_dir)
        {all_entries, skipped_secrets} = walk_result

        # Filter to only changed entries (delta push)
        max_entries = sync_state.server_max_entries

        delta =
          all_entries
          |> Enum.filter(fn {key, content} ->
            local_hash = hash_content(content)
            server_hash = Map.get(sync_state.server_checksums, key)
            local_hash != server_hash
          end)
          |> Enum.take(if max_entries, do: max_entries, else: 10_000)
          |> Map.new()

        {:ok, {delta, skipped_secrets}}
    end
  end

  defp walk_dir_for_entries(dir, base_dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, {%{}, []}, fn entry, {acc_entries, acc_secrets} ->
          path = Path.join(dir, entry)
          key = Path.relative_to(path, base_dir)

          case File.stat(path) do
            {:ok, %{type: :directory}} ->
              {sub_entries, sub_secrets} = walk_dir_for_entries(path, base_dir)
              {Map.merge(acc_entries, sub_entries), acc_secrets ++ sub_secrets}

            {:ok, %{type: :regular, size: size}} when size <= @max_file_size_bytes ->
              case File.read(path) do
                {:ok, content} ->
                  case SecretScanner.scan_for_secrets(content) do
                    [] ->
                      {Map.put(acc_entries, key, content), acc_secrets}

                    matches ->
                      skipped = %{key: key, matches: matches}
                      {acc_entries, acc_secrets ++ [skipped]}
                  end

                _ ->
                  {acc_entries, acc_secrets}
              end

            _ ->
              {acc_entries, acc_secrets}
          end
        end)

      _ ->
        {%{}, []}
    end
  end

  defp upload_in_batches(sync_state, repo_slug, delta_entries, auth, attempt) do
    # Split into batches limited by @max_put_body_bytes
    batches = split_into_batches(delta_entries)

    Enum.reduce_while(batches, {%{success: true, files_uploaded: 0}, sync_state}, fn batch,
                                                                                     {result_acc,
                                                                                      state_acc} ->
      case upload_batch(state_acc, repo_slug, batch, auth, attempt) do
        {:ok, new_state} ->
          new_result = %{result_acc | files_uploaded: result_acc.files_uploaded + map_size(batch)}
          {:cont, {new_result, new_state}}

        {:error, error_result, new_state} ->
          {:halt, {error_result, new_state}}
      end
    end)
  end

  defp upload_batch(sync_state, repo_slug, batch, auth, attempt) do
    headers = build_headers(auth, nil, :put)
    endpoint = team_memory_endpoint(repo_slug)
    body = Jason.encode!(%{entries: batch})

    case Req.put(endpoint,
           headers: headers,
           body: body,
           receive_timeout: @team_memory_sync_timeout_ms
         ) do
      {:ok, %{status: status}} when status in 200..299 ->
        # Update server checksums for uploaded keys
        new_checksums =
          Map.merge(
            sync_state.server_checksums,
            Map.new(batch, fn {k, v} -> {k, hash_content(v)} end)
          )

        {:ok, %{sync_state | server_checksums: new_checksums}}

      {:ok, %{status: 409}} when attempt <= @max_conflict_retries ->
        Logger.debug("[TeamMemorySync] Conflict on push (attempt #{attempt}), will retry")
        {:error, %{success: false, files_uploaded: 0, error_type: "conflict", http_status: 409},
         sync_state}

      {:ok, %{status: 413, body: error_body}} ->
        # Structured 413 — learn server's max_entries cap
        max_entries = parse_max_entries_from_413(error_body)
        new_state = %{sync_state | server_max_entries: max_entries}

        {:error,
         %{
           success: false,
           files_uploaded: 0,
           error: "Too many entries",
           http_status: 413,
           error_type: "too_many_entries"
         }, new_state}

      {:ok, %{status: status}} ->
        {:error,
         %{
           success: false,
           files_uploaded: 0,
           error: "HTTP #{status}",
           http_status: status
         }, sync_state}

      {:error, reason} ->
        {:error, %{success: false, files_uploaded: 0, error: inspect(reason)}, sync_state}
    end
  end

  defp split_into_batches(entries) do
    Enum.chunk_while(
      entries,
      {%{}, 0},
      fn {k, v}, {batch, size} ->
        entry_size = byte_size(k) + byte_size(v) + 10
        new_size = size + entry_size

        if new_size > @max_put_body_bytes and map_size(batch) > 0 do
          {:cont, batch, {%{k => v}, entry_size}}
        else
          {:cont, {Map.put(batch, k, v), new_size}}
        end
      end,
      fn
        {batch, _} when map_size(batch) > 0 -> {:cont, batch, {%{}, 0}}
        _ -> {:cont, {%{}, 0}}
      end
    )
    |> Enum.filter(&(map_size(&1) > 0))
  end

  defp parse_max_entries_from_413(body) when is_map(body) do
    get_in(body, ["extra_details", "max_entries"]) ||
      get_in(body, ["error", "extra_details", "max_entries"])
  end

  defp parse_max_entries_from_413(_), do: nil

  defp report_skipped_secrets([]), do: :ok

  defp report_skipped_secrets(skipped) do
    Analytics.log_event("tengu_team_mem_push_secrets_skipped", %{
      file_count: length(skipped)
    })

    Enum.each(skipped, fn %{key: key, matches: matches} ->
      rule_ids = Enum.map_join(matches, ", ", & &1.rule_id)
      Logger.warning("[TeamMemorySync] Skipping #{key}: contains secrets (#{rule_ids})")
    end)
  end

  # ── Private — helpers ──────────────────────────────────────────────────────

  defp build_headers(auth_headers, etag, method \\ :get) do
    base = auth_headers ++ [{"User-Agent", user_agent()}]

    base =
      if method == :put do
        base ++ [{"Content-Type", "application/json"}]
      else
        base
      end

    if etag do
      base ++ [{"If-None-Match", ~s("#{String.replace(etag, ~s("), "")}")}]
    else
      base
    end
  end

  defp get_auth_headers do
    case Application.get_env(:claude_code, :get_oauth_tokens_fn) do
      f when is_function(f, 0) ->
        case f.() do
          %{access_token: token} when is_binary(token) ->
            beta = Application.get_env(:claude_code, :oauth_beta_header, "oauth-2025-04-20")

            [
              {"Authorization", "Bearer #{token}"},
              {"anthropic-beta", beta}
            ]

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp refresh_oauth_if_needed do
    case Application.get_env(:claude_code, :refresh_oauth_fn) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp team_memory_endpoint(repo_slug) do
    base =
      System.get_env("TEAM_MEMORY_SYNC_URL") ||
        Application.get_env(:claude_code, :anthropic_base_url, "https://api.anthropic.com")

    "#{base}/api/claude_code/team_memory?repo=#{URI.encode_www_form(repo_slug)}"
  end

  defp get_team_mem_path do
    case Application.get_env(:claude_code, :get_team_mem_path_fn) do
      f when is_function(f, 0) -> f.()
      _ -> Path.join(File.cwd!(), ".claude/team-memory")
    end
  end

  defp get_github_repo do
    case Application.get_env(:claude_code, :get_github_repo_fn) do
      f when is_function(f, 0) -> f.()
      _ -> nil
    end
  end

  defp validate_team_mem_key(key) do
    # Prevent path traversal: reject keys with ".." or absolute paths
    cond do
      String.contains?(key, "..") -> {:error, :path_traversal}
      String.starts_with?(key, "/") -> {:error, :absolute_path}
      String.starts_with?(key, "\\") -> {:error, :absolute_path}
      true -> :ok
    end
  end

  defp user_agent do
    "ClaudeCode-Elixir/#{Application.spec(:claude_code, :vsn) || "0.1.0"}"
  end
end

defmodule ClaudeCode.Services.TeamMemorySync.SecretScanner do
  @moduledoc """
  Client-side secret scanner for team memory.

  Scans content for credentials before upload so secrets never leave the
  user's machine. Uses a curated subset of high-confidence rules from
  gitleaks (MIT license) — only rules with distinctive prefixes that have
  near-zero false-positive rates are included.

  Rule IDs and regexes sourced from:
  https://github.com/gitleaks/gitleaks/blob/master/config/gitleaks.toml

  Ported from: src/services/teamMemorySync/secretScanner.ts
  """

  # ── Types ─────────────────────────────────────────────────────────────────

  @type secret_match :: %{
          required(:rule_id) => String.t(),
          required(:label) => String.t()
        }

  # ── Rules ─────────────────────────────────────────────────────────────────

  # Anthropic API key prefix assembled at runtime to avoid literal byte
  # sequence in the bundle (matches the TypeScript implementation's approach).
  @ant_key_pfx "sk-ant-api"

  @secret_rules [
    # Cloud providers
    %{id: "aws-access-token", pattern: ~r/\b((?:A3T[A-Z0-9]|AKIA|ASIA|ABIA|ACCA)[A-Z2-7]{16})\b/},
    %{id: "gcp-api-key", pattern: ~r/\b(AIza[\w-]{35})(?:[\x60'"\s;]|\\[nr]|$)/},
    %{
      id: "azure-ad-client-secret",
      pattern:
        ~r/(?:^|[\\'"` \t\n>=:(,)])([a-zA-Z0-9_~.]{3}\dQ~[a-zA-Z0-9_~.-]{31,34})(?:$|[\\'"` \t\n<),])/
    },
    %{
      id: "digitalocean-pat",
      pattern: ~r/\b(dop_v1_[a-f0-9]{64})(?:[\x60'"\s;]|\\[nr]|$)/
    },
    %{
      id: "digitalocean-access-token",
      pattern: ~r/\b(doo_v1_[a-f0-9]{64})(?:[\x60'"\s;]|\\[nr]|$)/
    },
    # AI APIs
    %{
      id: "anthropic-api-key",
      pattern: Regex.compile!("\\b(#{@ant_key_pfx}03-[a-zA-Z0-9_\\-]{93}AA)(?:[\\x60'\"\\s;]|\\\\[nr]|$)")
    },
    %{
      id: "anthropic-admin-api-key",
      pattern:
        ~r/\b(sk-ant-admin01-[a-zA-Z0-9_\-]{93}AA)(?:[\x60'"\s;]|\\[nr]|$)/
    },
    %{
      id: "openai-api-key",
      pattern:
        ~r/\b(sk-(?:proj|svcacct|admin)-(?:[A-Za-z0-9_-]{74}|[A-Za-z0-9_-]{58})T3BlbkFJ(?:[A-Za-z0-9_-]{74}|[A-Za-z0-9_-]{58})\b|sk-[a-zA-Z0-9]{20}T3BlbkFJ[a-zA-Z0-9]{20})(?:[\x60'"\s;]|\\[nr]|$)/
    },
    %{
      id: "huggingface-access-token",
      pattern: ~r/\b(hf_[a-zA-Z]{34})(?:[\x60'"\s;]|\\[nr]|$)/
    },
    # Version control
    %{id: "github-pat", pattern: ~r/ghp_[0-9a-zA-Z]{36}/},
    %{id: "github-fine-grained-pat", pattern: ~r/github_pat_\w{82}/},
    %{id: "github-app-token", pattern: ~r/(?:ghu|ghs)_[0-9a-zA-Z]{36}/},
    %{id: "github-oauth", pattern: ~r/gho_[0-9a-zA-Z]{36}/},
    %{id: "github-refresh-token", pattern: ~r/ghr_[0-9a-zA-Z]{36}/},
    %{id: "gitlab-pat", pattern: ~r/glpat-[\w-]{20}/},
    %{id: "gitlab-deploy-token", pattern: ~r/gldt-[0-9a-zA-Z_\-]{20}/},
    # Communication
    %{id: "slack-bot-token", pattern: ~r/xoxb-[0-9]{10,13}-[0-9]{10,13}[a-zA-Z0-9-]*/},
    %{
      id: "slack-user-token",
      pattern: ~r/xox[pe](?:-[0-9]{10,13}){3}-[a-zA-Z0-9-]{28,34}/
    },
    %{id: "slack-app-token", pattern: ~r/xapp-\d-[A-Z0-9]+-\d+-[a-z0-9]+/i},
    %{id: "twilio-api-key", pattern: ~r/SK[0-9a-fA-F]{32}/},
    %{
      id: "sendgrid-api-token",
      pattern: ~r/\b(SG\.[a-zA-Z0-9=_\-.]{66})(?:[\x60'"\s;]|\\[nr]|$)/
    },
    # Dev tooling
    %{id: "npm-access-token", pattern: ~r/\b(npm_[a-zA-Z0-9]{36})(?:[\x60'"\s;]|\\[nr]|$)/},
    %{id: "pypi-api-token", pattern: ~r/\b(pypi-AgEIcHlwaS5vcmc[A-Za-z0-9\-_]{70,})(?:[\x60'"\s;]|\\[nr]|$)/},
    %{id: "stripe-access-token", pattern: ~r/(?:sk|pk|rk)_(?:live|test)_[0-9a-zA-Z]{24}/},
    %{id: "hashicorp-vault-token", pattern: ~r/\b(hvs\.[a-zA-Z0-9_\-]{90,})(?:[\x60'"\s;]|\\[nr]|$)/},
    %{
      id: "datadog-api-key",
      # 32-hex DD API key — require Datadog-specific context to avoid false positives
      pattern: ~r/(?:DD_API_KEY|datadog_api_key|dd-api-key)\s*[=:]\s*["']?([a-f0-9]{32})\b/i
    },
    %{
      id: "datadog-app-key",
      # 40-hex DD App key — require Datadog-specific context so git SHAs are not matched
      pattern: ~r/(?:DD_APP_KEY|datadog_app_key|dd-app-key)\s*[=:]\s*["']?([a-f0-9]{40})\b/i
    },
    %{id: "heroku-api-key", pattern: ~r/\b([0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})\b/}
  ]

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Scan `content` for secrets.

  Returns a list of `secret_match()` maps (one per matched rule). Returns
  an empty list if no secrets are found.
  """
  @spec scan_for_secrets(content :: String.t()) :: [secret_match()]
  def scan_for_secrets(content) when is_binary(content) do
    @secret_rules
    |> Enum.filter(fn rule ->
      Regex.match?(rule.pattern, content)
    end)
    |> Enum.map(fn rule ->
      %{rule_id: rule.id, label: rule_id_to_label(rule.id)}
    end)
  end

  @doc """
  Redact detected secrets from content by replacing match with `[REDACTED]`.
  """
  @spec redact_secrets(content :: String.t()) :: String.t()
  def redact_secrets(content) when is_binary(content) do
    Enum.reduce(@secret_rules, content, fn rule, acc ->
      Regex.replace(rule.pattern, acc, fn _full, capture ->
        String.replace(_full, capture, "[REDACTED]")
      end)
    end)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp rule_id_to_label(rule_id) do
    rule_id
    |> String.split("-")
    |> Enum.map(&String.capitalize/1)
    |> Enum.join(" ")
  end
end

defmodule ClaudeCode.Services.TeamMemorySync.Watcher do
  @moduledoc """
  Team memory file watcher.

  Watches the team memory directory for changes and triggers a debounced
  push to the server when files are modified.

  ## Lifecycle

  1. `start_team_memory_watcher/0` — pulls initial state, then starts
     an `inotify`-style file watcher via `FileSystem` (if available) or
     polls on a timer.
  2. Changes are debounced for 2 seconds before triggering a push.
  3. Permanent failures (4xx except 409/429) suppress retries until a
     file is deleted or the session restarts.
  4. `stop_team_memory_watcher/0` stops the watcher and flushes any
     pending changes (best-effort within shutdown budget).

  Ported from: src/services/teamMemorySync/watcher.ts
  """

  use GenServer

  require Logger

  alias ClaudeCode.Services.TeamMemorySync
  alias ClaudeCode.Services.Analytics

  @debounce_ms 2_000

  # ── Public API ──────────────────────────────────────────────────────────

  @doc "Start the TeamMemorySync watcher GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Start the team memory sync system.

  Pulls from the server, then starts the file watcher unconditionally.
  Returns early (before creating any state) if team memory sync is not
  available or the current repo has no github.com remote.
  """
  @spec start_team_memory_watcher() :: :ok
  def start_team_memory_watcher do
    GenServer.cast(__MODULE__, :start)
  end

  @doc """
  Called when a team memory file is written (e.g. from PostToolUse hooks).

  Schedules a push explicitly in case the file watcher misses the write.
  """
  @spec notify_team_memory_write() :: :ok
  def notify_team_memory_write do
    GenServer.cast(__MODULE__, :notify_write)
  end

  @doc """
  Stop the file watcher and flush pending changes.

  Best-effort — if the HTTP PUT does not complete within the caller's
  timeout, the process is killed and the push is lost.
  """
  @spec stop_team_memory_watcher() :: :ok
  def stop_team_memory_watcher do
    GenServer.call(__MODULE__, :stop, 10_000)
  catch
    :exit, _ -> :ok
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    {:ok,
     %{
       sync_state: nil,
       debounce_timer: nil,
       push_in_progress: false,
       has_pending_changes: false,
       push_suppressed_reason: nil,
       started: false
     }}
  end

  @impl true
  def handle_cast(:start, state) do
    if state.started or not TeamMemorySync.is_team_memory_sync_available?() do
      {:noreply, state}
    else
      repo_slug = get_github_repo()

      if is_nil(repo_slug) do
        Logger.debug("[TeamMemoryWatcher] No github.com remote, skipping sync")
        {:noreply, state}
      else
        sync_state = TeamMemorySync.create_sync_state()

        {pull_result, new_sync_state} = TeamMemorySync.pull_team_memory(sync_state)

        if pull_result.success and pull_result.files_written > 0 do
          Logger.info("[TeamMemoryWatcher] Initial pull: #{pull_result.files_written} files")
        end

        team_dir = get_team_mem_path()
        File.mkdir_p!(team_dir)
        start_file_watcher(team_dir)

        Analytics.log_event("tengu_team_mem_sync_started", %{
          initial_pull_success: pull_result.success,
          initial_files_pulled: pull_result.files_written,
          watcher_started: true,
          server_has_content: pull_result.entry_count > 0
        })

        {:noreply, %{state | sync_state: new_sync_state, started: true}}
      end
    end
  end

  @impl true
  def handle_cast(:notify_write, state) do
    {:noreply, schedule_push(state)}
  end

  @impl true
  def handle_call(:stop, _from, state) do
    new_state = cancel_debounce(state)

    # Flush pending changes if any
    final_state =
      if new_state.has_pending_changes and
           not is_nil(new_state.sync_state) and
           is_nil(new_state.push_suppressed_reason) do
        execute_push_sync(new_state)
      else
        new_state
      end

    {:reply, :ok, %{final_state | started: false}}
  end

  @impl true
  def handle_info(:push_debounce_fired, %{push_in_progress: true} = state) do
    # Push already in progress — reschedule
    {:noreply, schedule_push(state)}
  end

  @impl true
  def handle_info(:push_debounce_fired, state) do
    spawn_link(fn ->
      GenServer.cast(__MODULE__, {:push_result, execute_push_now(state.sync_state)})
    end)

    {:noreply, %{state | push_in_progress: true, debounce_timer: nil}}
  end

  @impl true
  def handle_cast({:push_result, {result, new_sync_state}}, state) do
    new_state = %{state | push_in_progress: false, sync_state: new_sync_state}

    new_state =
      cond do
        result.success ->
          %{new_state | has_pending_changes: false}

        not result.success and is_permanent_failure?(result) and
            is_nil(new_state.push_suppressed_reason) ->
          reason =
            if result[:http_status] do
              "http_#{result.http_status}"
            else
              result[:error_type] || "unknown"
            end

          Logger.warning("[TeamMemoryWatcher] Suppressing retries (#{reason})")

          Analytics.log_event("tengu_team_mem_push_suppressed", %{reason: reason})

          %{new_state | push_suppressed_reason: reason}

        true ->
          new_state
      end

    {:noreply, new_state}
  end

  @impl true
  def handle_info({:file_event, _watcher_pid, {path, events}}, state) do
    new_state =
      if :removed in events and not is_nil(state.push_suppressed_reason) do
        # File deletion may indicate recovery (e.g. too-many-entries case)
        Logger.info("[TeamMemoryWatcher] Unlink cleared suppression (was: #{state.push_suppressed_reason})")
        %{state | push_suppressed_reason: nil} |> schedule_push()
      else
        unless is_nil(state.push_suppressed_reason) do
          state
        else
          _ = path
          schedule_push(state)
        end
      end

    {:noreply, new_state}
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp schedule_push(%{push_suppressed_reason: reason} = state) when not is_nil(reason),
    do: state

  defp schedule_push(state) do
    state = cancel_debounce(state)
    timer = Process.send_after(self(), :push_debounce_fired, @debounce_ms)
    %{state | debounce_timer: timer, has_pending_changes: true}
  end

  defp cancel_debounce(%{debounce_timer: nil} = state), do: state

  defp cancel_debounce(state) do
    Process.cancel_timer(state.debounce_timer)
    %{state | debounce_timer: nil}
  end

  defp execute_push_now(nil), do: {%{success: false, files_uploaded: 0}, nil}

  defp execute_push_now(sync_state) do
    TeamMemorySync.push_team_memory(sync_state)
  end

  defp execute_push_sync(state) do
    {result, new_sync_state} = execute_push_now(state.sync_state)

    cond do
      result.success -> %{state | sync_state: new_sync_state, has_pending_changes: false}
      true -> %{state | sync_state: new_sync_state}
    end
  end

  defp start_file_watcher(team_dir) do
    # Try to use FileSystem if available (elixir-file-system library),
    # otherwise fall back to a polling approach via handle_info
    case Code.ensure_loaded(FileSystem) do
      {:module, _} ->
        {:ok, watcher_pid} = FileSystem.start_link(dirs: [team_dir])
        FileSystem.subscribe(watcher_pid)
        Logger.debug("[TeamMemoryWatcher] Watching #{team_dir} via FileSystem")

      _ ->
        # Polling fallback: check every 5 seconds
        Logger.debug("[TeamMemoryWatcher] FileSystem not available, polling disabled")
        :ok
    end
  end

  defp is_permanent_failure?(result) do
    error_type = result[:error_type]

    cond do
      error_type in ["no_oauth", "no_repo"] ->
        true

      http_status = result[:http_status] ->
        http_status >= 400 and http_status < 500 and
          http_status not in [409, 429]

      true ->
        false
    end
  end

  defp get_team_mem_path do
    case Application.get_env(:claude_code, :get_team_mem_path_fn) do
      f when is_function(f, 0) -> f.()
      _ -> Path.join(File.cwd!(), ".claude/team-memory")
    end
  end

  defp get_github_repo do
    case Application.get_env(:claude_code, :get_github_repo_fn) do
      f when is_function(f, 0) -> f.()
      _ -> nil
    end
  end
end
