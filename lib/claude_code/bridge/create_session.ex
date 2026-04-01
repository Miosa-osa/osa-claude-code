defmodule ClaudeCode.Bridge.CreateSession do
  @moduledoc """
  HTTP operations for bridge session lifecycle.

  Ported from: src/bridge/createSession.ts

  Provides:
  - `create_bridge_session/1` — POST /v1/sessions
  - `get_bridge_session/2`    — GET /v1/sessions/{id}
  - `archive_bridge_session/2` — POST /v1/sessions/{id}/archive
  - `update_bridge_session_title/3` — PATCH /v1/sessions/{id}

  All functions use the ccr-byoc-2025-07-29 beta header and require an
  org UUID header. The Sessions API is a separate gate from the Environments
  API (bridgeApi.ts) — different beta header, different auth scope.
  """

  require Logger

  @beta_header "ccr-byoc-2025-07-29"
  @default_timeout_ms 10_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Create a session on a bridge environment via POST /v1/sessions.

  Options:
  - `:environment_id`   (required)
  - `:events`           (required, list of SDK messages)
  - `:base_url`         (optional, defaults to OAuth config URL)
  - `:get_access_token` (optional, falls back to OAuth keychain)
  - `:title`            (optional)
  - `:git_repo_url`     (optional)
  - `:branch`           (optional)
  - `:permission_mode`  (optional)
  - `:tags`             (optional)

  Returns `{:ok, session_id}` or `{:error, reason}`.
  """
  @spec create_bridge_session(keyword()) :: {:ok, String.t()} | {:error, any()}
  def create_bridge_session(opts) do
    environment_id = Keyword.fetch!(opts, :environment_id)
    events = Keyword.get(opts, :events, [])
    base_url = Keyword.get(opts, :base_url) || default_base_url()
    get_access_token = Keyword.get(opts, :get_access_token, &default_access_token/0)

    with {:ok, access_token} <- resolve_token(get_access_token),
         {:ok, org_uuid} <- get_org_uuid() do
      body =
        %{
          events: events,
          environment_id: environment_id,
          source: "remote-control"
        }
        |> maybe_put(:title, opts[:title])
        |> maybe_put(:permission_mode, opts[:permission_mode])
        |> maybe_put(:tags, opts[:tags])

      headers = build_headers(access_token, org_uuid)
      url = "#{base_url}/v1/sessions"

      case http_post(url, body, headers) do
        {:ok, %{status: status, body: resp_body}} when status in [200, 201] ->
          extract_session_id(resp_body)

        {:ok, %{status: status, body: resp_body}} ->
          detail = extract_detail(resp_body)
          Logger.debug("[bridge] Session creation failed #{status}#{detail_suffix(detail)}")
          {:error, {:http_error, status}}

        {:error, reason} ->
          Logger.debug("[bridge] Session creation request failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  @doc """
  Fetch a bridge session via GET /v1/sessions/{id}.

  Returns `{:ok, %{environment_id: id, title: title}}` or `{:error, reason}`.
  """
  @spec get_bridge_session(String.t(), keyword()) ::
          {:ok, %{optional(:environment_id) => String.t(), optional(:title) => String.t()}}
          | {:error, any()}
  def get_bridge_session(session_id, opts \\ []) do
    base_url = Keyword.get(opts, :base_url) || default_base_url()
    get_access_token = Keyword.get(opts, :get_access_token, &default_access_token/0)

    with {:ok, access_token} <- resolve_token(get_access_token),
         {:ok, org_uuid} <- get_org_uuid() do
      headers = build_headers(access_token, org_uuid)
      url = "#{base_url}/v1/sessions/#{session_id}"
      Logger.debug("[bridge] Fetching session #{session_id}")

      case http_get(url, headers) do
        {:ok, %{status: 200, body: resp_body}} ->
          result = %{}
          result = maybe_put(result, :environment_id, resp_body["environment_id"])
          result = maybe_put(result, :title, resp_body["title"])
          {:ok, result}

        {:ok, %{status: status, body: resp_body}} ->
          detail = extract_detail(resp_body)
          Logger.debug("[bridge] Session fetch failed #{status}#{detail_suffix(detail)}")
          {:error, {:http_error, status}}

        {:error, reason} ->
          Logger.debug("[bridge] Session fetch request failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  @doc """
  Archive a bridge session via POST /v1/sessions/{id}/archive.

  409 (already archived) is treated as success. Best-effort — callers should
  wrap with error handling. No try/catch here; 5xx/timeouts/network errors
  propagate.
  """
  @spec archive_bridge_session(String.t(), keyword()) :: :ok | {:error, any()}
  def archive_bridge_session(session_id, opts \\ []) do
    base_url = Keyword.get(opts, :base_url) || default_base_url()
    get_access_token = Keyword.get(opts, :get_access_token, &default_access_token/0)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with {:ok, access_token} <- resolve_token(get_access_token),
         {:ok, org_uuid} <- get_org_uuid() do
      headers = build_headers(access_token, org_uuid)
      url = "#{base_url}/v1/sessions/#{session_id}/archive"
      Logger.debug("[bridge] Archiving session #{session_id}")

      case http_post(url, %{}, headers, timeout_ms) do
        {:ok, %{status: 200}} ->
          Logger.debug("[bridge] Session #{session_id} archived successfully")
          :ok

        {:ok, %{status: 409}} ->
          Logger.debug("[bridge] Session #{session_id} already archived (409)")
          :ok

        {:ok, %{status: status, body: resp_body}} ->
          detail = extract_detail(resp_body)
          Logger.debug("[bridge] Session archive failed #{status}#{detail_suffix(detail)}")
          {:error, {:http_error, status}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Update the title of a bridge session via PATCH /v1/sessions/{id}.

  Errors are logged and swallowed — title sync is best-effort.
  """
  @spec update_bridge_session_title(String.t(), String.t(), keyword()) :: :ok
  def update_bridge_session_title(session_id, title, opts \\ []) do
    base_url = Keyword.get(opts, :base_url) || default_base_url()
    get_access_token = Keyword.get(opts, :get_access_token, &default_access_token/0)

    with {:ok, access_token} <- resolve_token(get_access_token),
         {:ok, org_uuid} <- get_org_uuid() do
      headers = build_headers(access_token, org_uuid)
      # Retag cse_ → session_ for the compat API layer
      compat_id = ClaudeCode.Bridge.SessionIdCompat.to_compat_session_id(session_id)
      url = "#{base_url}/v1/sessions/#{compat_id}"
      Logger.debug("[bridge] Updating session title: #{compat_id} → #{title}")

      case http_patch(url, %{title: title}, headers) do
        {:ok, %{status: 200}} ->
          Logger.debug("[bridge] Session title updated successfully")
          :ok

        {:ok, %{status: status, body: resp_body}} ->
          detail = extract_detail(resp_body)
          Logger.debug("[bridge] Session title update failed #{status}#{detail_suffix(detail)}")
          :ok

        {:error, reason} ->
          Logger.debug("[bridge] Session title update request failed: #{inspect(reason)}")
          :ok
      end
    else
      _ -> :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp resolve_token(nil), do: {:error, :no_access_token_fn}

  defp resolve_token(getter) do
    case getter.() do
      nil -> {:error, :no_access_token}
      token -> {:ok, token}
    end
  end

  defp get_org_uuid do
    case ClaudeCode.OAuth.get_organization_uuid() do
      nil -> {:error, :no_org_uuid}
      uuid -> {:ok, uuid}
    end
  end

  defp default_access_token do
    ClaudeCode.Auth.get_claude_ai_oauth_tokens()[:access_token]
  end

  defp default_base_url do
    ClaudeCode.OAuth.base_api_url()
  end

  defp build_headers(access_token, org_uuid) do
    %{
      "Authorization" => "Bearer #{access_token}",
      "Content-Type" => "application/json",
      "anthropic-version" => "2023-06-01",
      "anthropic-beta" => @beta_header,
      "x-organization-uuid" => org_uuid
    }
  end

  defp http_post(url, body, headers, timeout_ms \\ @default_timeout_ms) do
    do_request(:post, url, body, headers, timeout_ms)
  end

  defp http_get(url, headers) do
    charlist_url = String.to_charlist(url)

    httpc_headers =
      Enum.map(headers, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    case :httpc.request(
           :get,
           {charlist_url, httpc_headers},
           [{:timeout, @default_timeout_ms}],
           [{:body_format, :string}]
         ) do
      {:ok, {{_proto, status, _reason}, _resp_headers, resp_body}} ->
        {:ok, %{status: status, body: decode_body(resp_body)}}

      {:error, reason} ->
        {:error, {:network_error, reason}}
    end
  end

  defp http_patch(url, body, headers) do
    do_request(:patch, url, body, headers, @default_timeout_ms)
  end

  defp do_request(method, url, body, headers, timeout_ms) do
    encoded = Jason.encode!(body)
    charlist_url = String.to_charlist(url)

    httpc_headers =
      Enum.map(headers, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    case :httpc.request(
           method,
           {charlist_url, httpc_headers, ~c"application/json", String.to_charlist(encoded)},
           [{:timeout, timeout_ms}],
           [{:body_format, :string}]
         ) do
      {:ok, {{_proto, status, _reason}, _resp_headers, resp_body}} ->
        {:ok, %{status: status, body: decode_body(resp_body)}}

      {:error, reason} ->
        {:error, {:network_error, reason}}
    end
  end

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

  defp extract_session_id(%{"id" => id}) when is_binary(id), do: {:ok, id}

  defp extract_session_id(_) do
    Logger.debug("[bridge] No session ID in response")
    {:error, :missing_session_id}
  end

  defp extract_detail(body) do
    case body do
      %{"message" => msg} when is_binary(msg) -> msg
      %{"error" => %{"message" => msg}} when is_binary(msg) -> msg
      _ -> nil
    end
  end

  defp detail_suffix(nil), do: ""
  defp detail_suffix(detail), do: ": #{detail}"

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
