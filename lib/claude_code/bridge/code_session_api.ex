defmodule ClaudeCode.Bridge.CodeSessionApi do
  @moduledoc """
  Thin HTTP wrappers for the CCR v2 code-session API.

  Ported from: src/bridge/codeSessionApi.ts

  Used by the env-less bridge (v2) path. Callers supply explicit
  `access_token` and `base_url` — no implicit auth or config reads.

  - `create_code_session/5`      — POST /v1/code/sessions
  - `fetch_remote_credentials/5` — POST /v1/code/sessions/{id}/bridge
  """

  require Logger

  @anthropic_version "2023-06-01"
  @default_timeout_ms 10_000

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type remote_credentials :: %{
          worker_jwt: String.t(),
          api_base_url: String.t(),
          expires_in: non_neg_integer(),
          worker_epoch: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Create a CCR v2 code session.

  Returns the `cse_*` session ID on success, or `nil` on failure.
  """
  @spec create_code_session(
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          [String.t()] | nil
        ) :: {:ok, String.t()} | {:error, any()}
  def create_code_session(base_url, access_token, title, timeout_ms \\ @default_timeout_ms, tags \\ nil) do
    url = "#{base_url}/v1/code/sessions"

    body =
      %{title: title, bridge: %{}}
      |> maybe_put_tags(tags)

    case http_post(url, body, oauth_headers(access_token), timeout_ms) do
      {:ok, %{status: status, body: resp_body}} when status in [200, 201] ->
        extract_session_id(resp_body)

      {:ok, %{status: status, body: resp_body}} ->
        Logger.debug("[code-session] Session create failed #{status}#{detail_suffix(resp_body)}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        Logger.debug("[code-session] Session create request failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Fetch worker credentials from POST /v1/code/sessions/{id}/bridge.

  Each call bumps the server-side `worker_epoch` — it IS the register.
  Returns `{:ok, remote_credentials}` or `{:error, reason}`.
  """
  @spec fetch_remote_credentials(
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          String.t() | nil
        ) :: {:ok, remote_credentials()} | {:error, any()}
  def fetch_remote_credentials(
        session_id,
        base_url,
        access_token,
        timeout_ms \\ @default_timeout_ms,
        trusted_device_token \\ nil
      ) do
    url = "#{base_url}/v1/code/sessions/#{session_id}/bridge"

    headers =
      oauth_headers(access_token)
      |> maybe_put_device_header(trusted_device_token)

    case http_post(url, %{}, headers, timeout_ms) do
      {:ok, %{status: 200, body: resp_body}} ->
        extract_credentials(resp_body)

      {:ok, %{status: status, body: resp_body}} ->
        Logger.debug("[code-session] /bridge failed #{status}#{detail_suffix(resp_body)}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        Logger.debug("[code-session] /bridge request failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp oauth_headers(access_token) do
    %{
      "Authorization" => "Bearer #{access_token}",
      "Content-Type" => "application/json",
      "anthropic-version" => @anthropic_version
    }
  end

  defp maybe_put_device_header(headers, nil), do: headers

  defp maybe_put_device_header(headers, token) do
    Map.put(headers, "X-Trusted-Device-Token", token)
  end

  defp maybe_put_tags(body, nil), do: body
  defp maybe_put_tags(body, []), do: body
  defp maybe_put_tags(body, tags), do: Map.put(body, :tags, tags)

  defp http_post(url, body, headers, timeout_ms) do
    encoded = Jason.encode!(body)
    charlist_url = String.to_charlist(url)

    httpc_headers =
      Enum.map(headers, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    case :httpc.request(
           :post,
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

  defp extract_session_id(%{"session" => %{"id" => id}}) when is_binary(id) do
    if String.starts_with?(id, "cse_") do
      {:ok, id}
    else
      Logger.debug("[code-session] session.id does not start with cse_: #{id}")
      {:error, :invalid_session_id}
    end
  end

  defp extract_session_id(data) do
    Logger.debug("[code-session] No session.id (cse_*) in response: #{inspect(data)}")
    {:error, :missing_session_id}
  end

  defp extract_credentials(data) do
    with {:ok, jwt} when is_binary(jwt) <- Map.fetch(data, "worker_jwt"),
         {:ok, expires_in} when is_integer(expires_in) <- Map.fetch(data, "expires_in"),
         {:ok, api_base_url} when is_binary(api_base_url) <- Map.fetch(data, "api_base_url"),
         {:ok, raw_epoch} <- Map.fetch(data, "worker_epoch"),
         {:ok, epoch} <- parse_epoch(raw_epoch) do
      {:ok,
       %{
         worker_jwt: jwt,
         api_base_url: api_base_url,
         expires_in: expires_in,
         worker_epoch: epoch
       }}
    else
      :error ->
        Logger.debug("[code-session] /bridge response malformed: #{inspect(data)}")
        {:error, :malformed_response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # protojson serializes int64 as a string to avoid JS precision loss;
  # Go may also return a number.
  defp parse_epoch(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} -> {:ok, n}
      _ -> {:error, :invalid_epoch}
    end
  end

  defp parse_epoch(raw) when is_integer(raw), do: {:ok, raw}
  defp parse_epoch(_), do: {:error, :invalid_epoch}

  defp detail_suffix(body) do
    case body do
      %{"message" => msg} when is_binary(msg) -> ": #{msg}"
      %{"error" => %{"message" => msg}} when is_binary(msg) -> ": #{msg}"
      _ -> ""
    end
  end
end
