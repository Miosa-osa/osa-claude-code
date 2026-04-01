defmodule ClaudeCode.Bridge.Transport do
  @moduledoc """
  HTTP and WebSocket transport for the bridge API.

  Wraps all HTTP calls to the Anthropic Environments API:
  - `POST /v1/environments/bridge` — register environment
  - `GET  /v1/environments/:id/work/poll` — poll for work
  - `POST /v1/environments/:id/work/:wid/ack` — acknowledge work item
  - `POST /v1/environments/:id/work/:wid/stop` — stop work item
  - `POST /v1/environments/:id/work/:wid/heartbeat` — heartbeat
  - `DELETE /v1/environments/bridge/:id` — deregister environment
  - `POST /v1/sessions/:id/events` — send permission/result event
  - `POST /v1/sessions/:id/archive` — archive session
  - `POST /v1/environments/:id/bridge/reconnect` — reconnect session

  ## Path injection prevention

  All server-provided IDs (environment IDs, work IDs, session IDs) are
  validated against `^[a-zA-Z0-9_-]+$` before being interpolated into URL
  paths. This prevents path traversal attacks where a crafted ID containing
  `../` or `/` would escape the intended path segment.

  ## Auth

  Bridge API calls use two different token types:
  - `oauth_token` — the user's OAuth token (long-lived, refresh-able)
  - `session_token` — the session-ingress JWT (short-lived, per-session)

  The poll endpoint uses the `environment_secret` (opaque string returned
  at registration) instead of an OAuth token.
  """

  require Logger

  @beta_header "environments-2025-11-01"
  @safe_id_pattern ~r/^[a-zA-Z0-9_-]+$/

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type config :: %{
          base_url: String.t(),
          runner_version: String.t(),
          get_oauth_token: (-> String.t() | nil),
          get_device_token: (-> String.t() | nil)
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Register a bridge environment. Returns `{:ok, %{environment_id, environment_secret}}`
  or `{:error, reason}`.
  """
  @spec register_environment(config(), map()) ::
          {:ok, %{environment_id: String.t(), environment_secret: String.t()}}
          | {:error, term()}
  def register_environment(cfg, bridge_config) do
    with {:ok, token} <- get_oauth_token(cfg) do
      body = %{
        "machine_name" => bridge_config.machine_name,
        "directory" => bridge_config.dir,
        "branch" => bridge_config.branch,
        "git_repo_url" => bridge_config.git_repo_url,
        "max_sessions" => bridge_config.max_sessions,
        "metadata" => %{"worker_type" => bridge_config.worker_type}
      }

      body =
        if Map.get(bridge_config, :reuse_environment_id) do
          Map.put(body, "environment_id", bridge_config.reuse_environment_id)
        else
          body
        end

      url = "#{cfg.base_url}/v1/environments/bridge"

      case do_post(url, body, build_headers(cfg, token)) do
        {:ok, 200, %{"environment_id" => env_id, "environment_secret" => env_secret}} ->
          {:ok, %{environment_id: env_id, environment_secret: env_secret}}

        {:ok, status, data} ->
          {:error, map_http_error(status, data, "Registration")}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Long-poll for work. Returns `{:ok, work_response}` when work is available,
  `{:ok, nil}` when the poll times out with no work, or `{:error, reason}`.
  """
  @spec poll_for_work(config(), String.t(), String.t(), keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def poll_for_work(cfg, environment_id, environment_secret, opts \\ []) do
    with :ok <- validate_id(environment_id, "environmentId") do
      params = if opts[:reclaim_older_than_ms] do
        "?reclaim_older_than_ms=#{opts[:reclaim_older_than_ms]}"
      else
        ""
      end

      url = "#{cfg.base_url}/v1/environments/#{environment_id}/work/poll#{params}"
      headers = build_headers(cfg, environment_secret)

      case do_get(url, headers, receive_timeout: 12_000) do
        {:ok, 200, nil} -> {:ok, nil}
        {:ok, 200, %{} = work} -> {:ok, work}
        {:ok, 204, _} -> {:ok, nil}
        {:ok, status, data} -> {:error, map_http_error(status, data, "Poll")}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Acknowledge a work item using the session token."
  @spec acknowledge_work(config(), String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def acknowledge_work(cfg, environment_id, work_id, session_token) do
    with :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(work_id, "workId") do
      url = "#{cfg.base_url}/v1/environments/#{environment_id}/work/#{work_id}/ack"

      case do_post(url, %{}, build_headers(cfg, session_token)) do
        {:ok, status, _} when status in [200, 204] -> :ok
        {:ok, status, data} -> {:error, map_http_error(status, data, "Acknowledge")}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Stop a work item."
  @spec stop_work(config(), String.t(), String.t(), boolean()) ::
          :ok | {:error, term()}
  def stop_work(cfg, environment_id, work_id, force) do
    with {:ok, token} <- get_oauth_token(cfg),
         :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(work_id, "workId") do
      url = "#{cfg.base_url}/v1/environments/#{environment_id}/work/#{work_id}/stop"
      body = %{"force" => force}

      case do_post(url, body, build_headers(cfg, token)) do
        {:ok, status, _} when status in [200, 204] -> :ok
        {:ok, status, data} -> {:error, map_http_error(status, data, "StopWork")}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Send a heartbeat to extend the work item lease. Returns `{:ok, %{lease_extended, state}}`."
  @spec heartbeat_work(config(), String.t(), String.t(), String.t()) ::
          {:ok, %{lease_extended: boolean(), state: String.t()}} | {:error, term()}
  def heartbeat_work(cfg, environment_id, work_id, session_token) do
    with :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(work_id, "workId") do
      url = "#{cfg.base_url}/v1/environments/#{environment_id}/work/#{work_id}/heartbeat"

      case do_post(url, %{}, build_headers(cfg, session_token)) do
        {:ok, 200, %{"lease_extended" => le, "state" => st}} ->
          {:ok, %{lease_extended: le, state: st}}

        {:ok, status, data} ->
          {:error, map_http_error(status, data, "Heartbeat")}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Deregister (DELETE) a bridge environment on graceful shutdown."
  @spec deregister_environment(config(), String.t()) :: :ok | {:error, term()}
  def deregister_environment(cfg, environment_id) do
    with {:ok, token} <- get_oauth_token(cfg),
         :ok <- validate_id(environment_id, "environmentId") do
      url = "#{cfg.base_url}/v1/environments/bridge/#{environment_id}"

      case do_delete(url, build_headers(cfg, token)) do
        {:ok, status, _} when status in [200, 204] -> :ok
        {:ok, status, data} -> {:error, map_http_error(status, data, "Deregister")}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Send a permission response event to a session."
  @spec send_session_event(String.t(), map(), String.t()) :: :ok | {:error, term()}
  def send_session_event(session_id, event, session_token) do
    with :ok <- validate_id(session_id, "sessionId") do
      # This is called without a full cfg, so we build minimal headers directly.
      headers = [
        {"Authorization", "Bearer #{session_token}"},
        {"Content-Type", "application/json"},
        {"anthropic-version", "2023-06-01"},
        {"anthropic-beta", @beta_header}
      ]

      base_url = Application.get_env(:claude_code, :api_base_url, "https://api.anthropic.com")
      url = "#{base_url}/v1/sessions/#{session_id}/events"
      body = %{"events" => [event]}

      case do_post(url, body, headers) do
        {:ok, status, _} when status in [200, 204] -> :ok
        {:ok, status, data} -> {:error, map_http_error(status, data, "SendEvent")}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Archive a session (idempotent — 409 is treated as success)."
  @spec archive_session(config(), String.t()) :: :ok | {:error, term()}
  def archive_session(cfg, session_id) do
    with {:ok, token} <- get_oauth_token(cfg),
         :ok <- validate_id(session_id, "sessionId") do
      url = "#{cfg.base_url}/v1/sessions/#{session_id}/archive"

      case do_post(url, %{}, build_headers(cfg, token)) do
        {:ok, status, _} when status in [200, 204, 409] -> :ok
        {:ok, status, data} -> {:error, map_http_error(status, data, "ArchiveSession")}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Reconnect a session to an environment (for --session-id resume)."
  @spec reconnect_session(config(), String.t(), String.t()) :: :ok | {:error, term()}
  def reconnect_session(cfg, environment_id, session_id) do
    with {:ok, token} <- get_oauth_token(cfg),
         :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(session_id, "sessionId") do
      url = "#{cfg.base_url}/v1/environments/#{environment_id}/bridge/reconnect"
      body = %{"session_id" => session_id}

      case do_post(url, body, build_headers(cfg, token)) do
        {:ok, status, _} when status in [200, 204] -> :ok
        {:ok, status, data} -> {:error, map_http_error(status, data, "ReconnectSession")}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp get_oauth_token(cfg) do
    case cfg.get_oauth_token.() do
      nil -> {:error, :no_oauth_token}
      token -> {:ok, token}
    end
  end

  defp build_headers(cfg, token) do
    base = [
      {"Authorization", "Bearer #{token}"},
      {"Content-Type", "application/json"},
      {"anthropic-version", "2023-06-01"},
      {"anthropic-beta", @beta_header},
      {"x-environment-runner-version", cfg.runner_version}
    ]

    case cfg.get_device_token.() do
      nil -> base
      device_token -> [{"X-Trusted-Device-Token", device_token} | base]
    end
  end

  defp validate_id(id, label) do
    if Regex.match?(@safe_id_pattern, id) do
      :ok
    else
      {:error, {:unsafe_id, label, id}}
    end
  end

  defp do_get(url, headers, opts) do
    timeout = Keyword.get(opts, :receive_timeout, 10_000)

    case Req.get(url, headers: headers, receive_timeout: timeout) do
      {:ok, %{status: status, body: body}} -> {:ok, status, body}
      {:error, reason} -> {:error, {:http_get_failed, reason}}
    end
  end

  defp do_post(url, body, headers) do
    json_body = Jason.encode!(body)

    case Req.post(url, body: json_body, headers: headers, receive_timeout: 12_000) do
      {:ok, %{status: status, body: body}} -> {:ok, status, body}
      {:error, reason} -> {:error, {:http_post_failed, reason}}
    end
  end

  defp do_delete(url, headers) do
    case Req.delete(url, headers: headers, receive_timeout: 10_000) do
      {:ok, %{status: status, body: body}} -> {:ok, status, body}
      {:error, reason} -> {:error, {:http_delete_failed, reason}}
    end
  end

  defp map_http_error(401, data, ctx),
    do: {:fatal, 401, :auth_failed, "#{ctx}: Authentication failed (401). #{extract_detail(data)}"}

  defp map_http_error(403, data, ctx),
    do: {:fatal, 403, :access_denied, "#{ctx}: Access denied (403). #{extract_detail(data)}"}

  defp map_http_error(404, data, ctx),
    do: {:fatal, 404, :not_found, extract_detail(data) || "#{ctx}: Not found (404)"}

  defp map_http_error(410, data, _ctx),
    do: {:fatal, 410, :environment_expired, extract_detail(data) || "Remote Control session has expired."}

  defp map_http_error(429, _data, ctx),
    do: {:retryable, 429, "#{ctx}: Rate limited (429). Polling too frequently."}

  defp map_http_error(status, data, ctx),
    do: {:retryable, status, "#{ctx}: Failed with status #{status}. #{extract_detail(data)}"}

  defp extract_detail(data) when is_map(data) do
    get_in(data, ["error", "message"]) || get_in(data, ["message"]) || ""
  end

  defp extract_detail(_), do: ""
end
