defmodule ClaudeCode.Bridge.Api do
  @moduledoc """
  HTTP client for the bridge environments API.

  Ported from: src/bridge/bridgeApi.ts

  Provides typed wrappers around every REST endpoint the bridge uses:

  - `register_environment/2`     — POST /v1/environments/bridge
  - `poll_for_work/4`            — GET  .../work/poll
  - `acknowledge_work/4`         — POST .../work/{id}/ack
  - `stop_work/4`                — POST .../work/{id}/stop
  - `deregister_environment/2`   — DELETE /v1/environments/bridge/{id}
  - `archive_session/2`          — POST /v1/sessions/{id}/archive
  - `reconnect_session/3`        — POST /v1/environments/{id}/bridge/reconnect
  - `heartbeat_work/4`           — POST .../work/{id}/heartbeat
  - `send_permission_response/4` — POST /v1/sessions/{id}/events

  ## Error handling

  HTTP 4xx/5xx responses are mapped to structured error tuples:

  - `{:error, {:fatal, status, error_type, message}}` — 401, 403, 404, 410
  - `{:error, {:rate_limited, message}}`              — 429
  - `{:error, {:http_error, status, message}}`        — other 4xx / 5xx

  Fatal errors should stop the bridge; transient errors should be retried
  with exponential back-off by the caller.
  """

  require Logger

  @beta_header "environments-2025-11-01"
  @safe_id_pattern ~r/^[a-zA-Z0-9_-]+$/
  @anthropic_version "2023-06-01"

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type deps :: %{
          required(:base_url) => String.t(),
          required(:get_access_token) => (() -> String.t() | nil),
          required(:runner_version) => String.t(),
          optional(:on_debug) => (String.t() -> any()),
          optional(:on_auth_401) => (String.t() -> {:ok, boolean()} | {:error, any()}),
          optional(:get_trusted_device_token) => (() -> String.t() | nil)
        }

  @type work_response :: %{
          id: String.t(),
          type: String.t(),
          environment_id: String.t(),
          state: String.t(),
          data: map(),
          secret: String.t(),
          created_at: String.t()
        }

  @type permission_response_event :: %{
          type: String.t(),
          response: map()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Register a bridge environment with the server.

  Returns `{:ok, %{environment_id: id, environment_secret: secret}}` on
  success or `{:error, reason}` on failure.
  """
  @spec register_environment(deps(), map()) ::
          {:ok, %{environment_id: String.t(), environment_secret: String.t()}}
          | {:error, any()}
  def register_environment(deps, config) do
    debug(deps, "[bridge:api] POST /v1/environments/bridge bridgeId=#{config[:bridge_id]}")

    body =
      %{
        machine_name: config[:machine_name],
        directory: config[:dir],
        branch: config[:branch],
        git_repo_url: config[:git_repo_url],
        max_sessions: config[:max_sessions],
        metadata: %{worker_type: config[:worker_type]}
      }
      |> maybe_put(:environment_id, config[:reuse_environment_id])

    with {:ok, access_token} <- resolve_auth(deps),
         {:ok, resp} <- post_with_oauth_retry(deps, "/v1/environments/bridge", body, access_token) do
      handle_error_status(resp.status, resp.body, "Registration")

      debug(deps, "[bridge:api] POST /v1/environments/bridge -> #{resp.status}")
      {:ok, %{environment_id: resp.body["environment_id"], environment_secret: resp.body["environment_secret"]}}
    end
  end

  @doc """
  Long-poll for a work item on the given environment.

  Returns `{:ok, work_response}`, `{:ok, nil}` (no work), or `{:error, reason}`.
  """
  @spec poll_for_work(deps(), String.t(), String.t(), keyword()) ::
          {:ok, work_response() | nil} | {:error, any()}
  def poll_for_work(deps, environment_id, environment_secret, opts \\ []) do
    with :ok <- validate_id(environment_id, "environmentId") do
      reclaim_ms = opts[:reclaim_older_than_ms]
      query = if reclaim_ms, do: [reclaim_older_than_ms: reclaim_ms], else: []

      path = "/v1/environments/#{environment_id}/work/poll"

      case do_get(deps, path, environment_secret, query) do
        {:ok, %{status: status, body: body}} when status in [200, 204] ->
          if body && body != "" && body != %{} do
            debug(deps, "[bridge:api] GET .../work/poll -> #{status} workId=#{body["id"]}")
            {:ok, body}
          else
            {:ok, nil}
          end

        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "Poll")
          {:error, {:http_error, status, extract_error_detail(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Acknowledge a work item using the session ingress token.
  """
  @spec acknowledge_work(deps(), String.t(), String.t(), String.t()) ::
          :ok | {:error, any()}
  def acknowledge_work(deps, environment_id, work_id, session_token) do
    with :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(work_id, "workId") do
      debug(deps, "[bridge:api] POST .../work/#{work_id}/ack")
      path = "/v1/environments/#{environment_id}/work/#{work_id}/ack"

      case do_post(deps, path, %{}, session_token) do
        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "Acknowledge")
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Stop a work item (force or graceful).
  """
  @spec stop_work(deps(), String.t(), String.t(), boolean()) :: :ok | {:error, any()}
  def stop_work(deps, environment_id, work_id, force) do
    with :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(work_id, "workId"),
         {:ok, access_token} <- resolve_auth(deps) do
      path = "/v1/environments/#{environment_id}/work/#{work_id}/stop"

      case do_post(deps, path, %{force: force}, access_token) do
        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "StopWork")
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Deregister (delete) the bridge environment on graceful shutdown.
  """
  @spec deregister_environment(deps(), String.t()) :: :ok | {:error, any()}
  def deregister_environment(deps, environment_id) do
    with :ok <- validate_id(environment_id, "environmentId"),
         {:ok, access_token} <- resolve_auth(deps) do
      debug(deps, "[bridge:api] DELETE /v1/environments/bridge/#{environment_id}")
      path = "/v1/environments/bridge/#{environment_id}"

      case do_delete(deps, path, access_token) do
        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "Deregister")
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Archive a session so it no longer appears as active on the server.

  409 (already archived) is treated as success (idempotent).
  """
  @spec archive_session(deps(), String.t()) :: :ok | {:error, any()}
  def archive_session(deps, session_id) do
    with :ok <- validate_id(session_id, "sessionId"),
         {:ok, access_token} <- resolve_auth(deps) do
      debug(deps, "[bridge:api] POST /v1/sessions/#{session_id}/archive")
      path = "/v1/sessions/#{session_id}/archive"

      case do_post(deps, path, %{}, access_token) do
        {:ok, %{status: 409}} ->
          debug(deps, "[bridge:api] POST /v1/sessions/#{session_id}/archive -> 409 (already archived)")
          :ok

        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "ArchiveSession")
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Reconnect a session to an environment after a crash-recovery resume.
  """
  @spec reconnect_session(deps(), String.t(), String.t()) :: :ok | {:error, any()}
  def reconnect_session(deps, environment_id, session_id) do
    with :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(session_id, "sessionId"),
         {:ok, access_token} <- resolve_auth(deps) do
      path = "/v1/environments/#{environment_id}/bridge/reconnect"

      case do_post(deps, path, %{session_id: session_id}, access_token) do
        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "ReconnectSession")
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Send a lightweight heartbeat for an active work item.

  Returns the server's `{:ok, %{lease_extended: bool, state: string}}` response.
  """
  @spec heartbeat_work(deps(), String.t(), String.t(), String.t()) ::
          {:ok, %{lease_extended: boolean(), state: String.t()}} | {:error, any()}
  def heartbeat_work(deps, environment_id, work_id, session_token) do
    with :ok <- validate_id(environment_id, "environmentId"),
         :ok <- validate_id(work_id, "workId") do
      debug(deps, "[bridge:api] POST .../work/#{work_id}/heartbeat")
      path = "/v1/environments/#{environment_id}/work/#{work_id}/heartbeat"

      case do_post(deps, path, %{}, session_token) do
        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "Heartbeat")
          {:ok, %{lease_extended: body["lease_extended"], state: body["state"]}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Send a permission response event to a session.
  """
  @spec send_permission_response(deps(), String.t(), permission_response_event(), String.t()) ::
          :ok | {:error, any()}
  def send_permission_response(deps, session_id, event, session_token) do
    with :ok <- validate_id(session_id, "sessionId") do
      debug(deps, "[bridge:api] POST /v1/sessions/#{session_id}/events type=#{event[:type]}")
      path = "/v1/sessions/#{session_id}/events"

      case do_post(deps, path, %{events: [event]}, session_token) do
        {:ok, %{status: status, body: body}} ->
          handle_error_status(status, body, "SendPermissionResponseEvent")
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Validation helpers
  # ---------------------------------------------------------------------------

  @doc """
  Validate that a server-provided ID is safe to interpolate into a URL path.
  Returns `:ok` or `{:error, reason}`.
  """
  @spec validate_id(String.t(), String.t()) :: :ok | {:error, String.t()}
  def validate_id(id, label) when is_binary(id) and id != "" do
    if Regex.match?(@safe_id_pattern, id) do
      :ok
    else
      {:error, "Invalid #{label}: contains unsafe characters"}
    end
  end

  def validate_id(_id, label), do: {:error, "Invalid #{label}: empty or non-string"}

  @doc "Check whether an error type string indicates session/environment expiry."
  @spec expired_error_type?(String.t() | nil) :: boolean()
  def expired_error_type?(nil), do: false

  def expired_error_type?(error_type) do
    String.contains?(error_type, "expired") or String.contains?(error_type, "lifetime")
  end

  @doc """
  Check whether a fatal 403 error is suppressible (external_poll_sessions or
  environments:manage scope errors that don't affect core functionality).
  """
  @spec suppressible_403?(map()) :: boolean()
  def suppressible_403?(%{status: 403, message: msg}) when is_binary(msg) do
    String.contains?(msg, "external_poll_sessions") or
      String.contains?(msg, "environments:manage")
  end

  def suppressible_403?(_), do: false

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp resolve_auth(deps) do
    case deps.get_access_token.() do
      nil ->
        {:error,
         "Remote Control is only available with claude.ai subscriptions. Please use `/login` to sign in with your claude.ai account."}

      token ->
        {:ok, token}
    end
  end

  defp build_headers(access_token, runner_version, deps) do
    base = %{
      "Authorization" => "Bearer #{access_token}",
      "Content-Type" => "application/json",
      "anthropic-version" => @anthropic_version,
      "anthropic-beta" => @beta_header,
      "x-environment-runner-version" => runner_version
    }

    case Map.get(deps, :get_trusted_device_token) do
      nil ->
        base

      getter ->
        case getter.() do
          nil -> base
          token -> Map.put(base, "X-Trusted-Device-Token", token)
        end
    end
  end

  defp do_get(deps, path, access_token, query \\ []) do
    url = deps.base_url <> path
    headers = build_headers(access_token, deps.runner_version, deps)

    query_string =
      case query do
        [] -> ""
        qs -> "?" <> URI.encode_query(qs)
      end

    full_url = url <> query_string

    case :httpc.request(
           :get,
           {String.to_charlist(full_url),
            Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)},
           [{:timeout, 10_000}],
           [{:body_format, :string}]
         ) do
      {:ok, {{_proto, status, _reason}, _headers, body}} ->
        {:ok, %{status: status, body: decode_body(body)}}

      {:error, reason} ->
        {:error, {:network_error, reason}}
    end
  end

  defp do_post(deps, path, body, access_token) do
    url = deps.base_url <> path
    headers = build_headers(access_token, deps.runner_version, deps)
    encoded = Jason.encode!(body)

    case :httpc.request(
           :post,
           {String.to_charlist(url),
            Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end),
            ~c"application/json",
            String.to_charlist(encoded)},
           [{:timeout, 10_000}],
           [{:body_format, :string}]
         ) do
      {:ok, {{_proto, status, _reason}, _resp_headers, resp_body}} ->
        {:ok, %{status: status, body: decode_body(resp_body)}}

      {:error, reason} ->
        {:error, {:network_error, reason}}
    end
  end

  defp do_delete(deps, path, access_token) do
    url = deps.base_url <> path
    headers = build_headers(access_token, deps.runner_version, deps)

    case :httpc.request(
           :delete,
           {String.to_charlist(url),
            Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)},
           [{:timeout, 10_000}],
           [{:body_format, :string}]
         ) do
      {:ok, {{_proto, status, _reason}, _resp_headers, resp_body}} ->
        {:ok, %{status: status, body: decode_body(resp_body)}}

      {:error, reason} ->
        {:error, {:network_error, reason}}
    end
  end

  # Single-retry on 401 with OAuth token refresh.
  defp post_with_oauth_retry(deps, path, body, access_token) do
    case do_post(deps, path, body, access_token) do
      {:ok, %{status: 401} = resp} ->
        case Map.get(deps, :on_auth_401) do
          nil ->
            {:ok, resp}

          refresh_fn ->
            case refresh_fn.(access_token) do
              {:ok, true} ->
                case resolve_auth(deps) do
                  {:ok, new_token} -> do_post(deps, path, body, new_token)
                  err -> err
                end

              _ ->
                {:ok, resp}
            end
        end

      other ->
        other
    end
  end

  defp handle_error_status(status, _body, _context) when status in [200, 204], do: :ok

  defp handle_error_status(status, body, context) do
    detail = extract_error_detail(body)
    error_type = extract_error_type(body)

    case status do
      401 ->
        msg =
          "#{context}: Authentication failed (401)#{if detail, do: ": #{detail}", else: ""}. " <>
            "Remote Control is only available with claude.ai subscriptions."

        throw({:fatal, 401, error_type, msg})

      403 ->
        msg =
          if expired_error_type?(error_type) do
            "Remote Control session has expired. Please restart with `claude remote-control` or /remote-control."
          else
            "#{context}: Access denied (403)#{if detail, do: ": #{detail}", else: ""}. Check your organization permissions."
          end

        throw({:fatal, 403, error_type, msg})

      404 ->
        msg =
          detail ||
            "#{context}: Not found (404). Remote Control may not be available for this organization."

        throw({:fatal, 404, error_type, msg})

      410 ->
        msg =
          detail ||
            "Remote Control session has expired. Please restart with `claude remote-control` or /remote-control."

        throw({:fatal, 410, error_type || "environment_expired", msg})

      429 ->
        throw({:rate_limited, "#{context}: Rate limited (429). Polling too frequently."})

      _ ->
        throw({:http_error, status, "#{context}: Failed with status #{status}#{if detail, do: ": #{detail}", else: ""}"})
    end
  end

  defp extract_error_detail(body) when is_map(body) do
    cond do
      is_binary(body["message"]) -> body["message"]
      is_map(body["error"]) and is_binary(body["error"]["message"]) -> body["error"]["message"]
      true -> nil
    end
  end

  defp extract_error_detail(_), do: nil

  defp extract_error_type(body) when is_map(body) do
    case body["error"] do
      %{"type" => type} when is_binary(type) -> type
      _ -> nil
    end
  end

  defp extract_error_type(_), do: nil

  defp decode_body(""), do: %{}
  defp decode_body(nil), do: %{}

  defp decode_body(body) when is_list(body), do: decode_body(List.to_string(body))

  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> %{}
    end
  end

  defp decode_body(body), do: body

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp debug(deps, msg) do
    case Map.get(deps, :on_debug) do
      nil -> :ok
      f -> f.(msg)
    end
  end
end
