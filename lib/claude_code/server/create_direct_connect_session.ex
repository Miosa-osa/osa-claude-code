defmodule ClaudeCode.Server.CreateDirectConnectSession do
  @moduledoc """
  Create a session on a direct-connect server.

  Ported from: src/server/createDirectConnectSession.ts

  Posts to `{server_url}/sessions`, validates the response, and returns a
  `DirectConnectConfig` map ready for use by `DirectConnectSessionManager`.

  Returns `{:error, reason}` on network, HTTP, or response-parsing failures.
  """

  alias ClaudeCode.Server.Types

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Config produced by a successful session creation."
  @type direct_connect_config :: %{
          server_url: String.t(),
          session_id: String.t(),
          ws_url: String.t(),
          auth_token: String.t() | nil
        }

  @typedoc "Result returned from `create_session/1`."
  @type create_result :: {:ok, %{config: direct_connect_config(), work_dir: String.t() | nil}}
                       | {:error, String.t()}

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Create a session on a direct-connect server.

  Options:
  * `:server_url`                   – base URL of the server (required)
  * `:auth_token`                   – optional Bearer token
  * `:cwd`                          – working directory for the session (required)
  * `:dangerously_skip_permissions` – if `true`, sends the skip-permissions flag

  Returns `{:ok, %{config: config, work_dir: work_dir}}` on success or
  `{:error, message}` on failure.

  Mirrors `createDirectConnectSession` in `src/server/createDirectConnectSession.ts`.
  """
  @spec create_session(keyword()) :: create_result()
  def create_session(opts) do
    server_url = Keyword.fetch!(opts, :server_url)
    auth_token = Keyword.get(opts, :auth_token)
    cwd = Keyword.fetch!(opts, :cwd)
    skip_perms = Keyword.get(opts, :dangerously_skip_permissions, false)

    headers =
      [{"content-type", "application/json"}]
      |> maybe_add_auth(auth_token)

    body_map = %{cwd: cwd}
    body_map = if skip_perms, do: Map.put(body_map, :dangerously_skip_permissions, true), else: body_map

    url = "#{server_url}/sessions"

    case Req.post(url, headers: headers, json: body_map) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        parse_response(body, server_url, auth_token)

      {:ok, %{status: status}} ->
        {:error, "Failed to create session: HTTP #{status}"}

      {:error, reason} ->
        {:error, "Failed to connect to server at #{server_url}: #{inspect(reason)}"}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp maybe_add_auth(headers, nil), do: headers
  defp maybe_add_auth(headers, token), do: [{"authorization", "Bearer #{token}"} | headers]

  defp parse_response(body, server_url, auth_token) do
    raw =
      case body do
        b when is_map(b) -> b
        b when is_binary(b) ->
          case Jason.decode(b) do
            {:ok, decoded} -> decoded
            {:error, _} -> %{}
          end
        _ -> %{}
      end

    case Types.parse_connect_response(raw) do
      {:ok, data} ->
        config = %{
          server_url: server_url,
          session_id: data.session_id,
          ws_url: data.ws_url,
          auth_token: auth_token
        }

        {:ok, %{config: config, work_dir: data.work_dir}}

      {:error, reason} ->
        {:error, "Invalid session response: #{reason}"}
    end
  end
end
