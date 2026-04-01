defmodule ClaudeCode.Commands.OauthRefresh do
  @moduledoc """
  OAuth token refresh command — disabled stub.

  Ported from: src/commands/oauth-refresh/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  OAuth token refresh is handled automatically by the auth layer
  (`ClaudeCode.Utils.Auth`) whenever an expired token is detected, not via
  a user-visible slash command. This module retains the command slot.
  """

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "oauth-refresh"
  def description, do: "Refresh OAuth tokens"
  def enabled?, do: false
  def hidden?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Token refresh logic
  # (Used programmatically by the auth layer, not via the slash command.)
  # ─────────────────────────────────────────────────────────────────────────────

  @oauth_token_url "https://claude.ai/oauth/token"
  @oauth_client_id "claude-code"

  @doc """
  Refresh the stored OAuth access token using the refresh token.

  Returns `{:ok, new_tokens}` on success or `{:error, reason}` on failure.
  """
  @spec refresh_tokens() :: {:ok, map()} | {:error, String.t()}
  def refresh_tokens do
    credentials_path = ClaudeCode.Utils.SecureStorage.credentials_path()

    with {:ok, content} <- File.read(credentials_path),
         {:ok, tokens} <- Jason.decode(content),
         refresh_token when not is_nil(refresh_token) <- Map.get(tokens, "refresh_token") do
      do_refresh(refresh_token)
    else
      {:error, :enoent} ->
        {:error, "No credentials found — please run /login"}

      {:error, reason} ->
        {:error, "Could not read credentials: #{inspect(reason)}"}

      nil ->
        {:error, "No refresh token available — please run /login"}
    end
  end

  defp do_refresh(refresh_token) do
    body =
      URI.encode_query(%{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh_token,
        "client_id" => @oauth_client_id
      })

    case :httpc.request(
           :post,
           {String.to_charlist(@oauth_token_url), [], "application/x-www-form-urlencoded",
            body},
           [{:timeout, 15_000}],
           []
         ) do
      {:ok, {{_, 200, _}, _, resp_body}} ->
        case Jason.decode(to_string(resp_body)) do
          {:ok, new_tokens} ->
            merged =
              Map.put_new_lazy(new_tokens, "expires_at", fn ->
                expires_in = Map.get(new_tokens, "expires_in", 3600)
                System.system_time(:millisecond) + expires_in * 1_000
              end)

            persist_refreshed_tokens(merged)

          {:error, _} ->
            {:error, "Failed to parse token refresh response"}
        end

      {:ok, {{_, status, _}, _, resp_body}} ->
        {:error, "Token refresh failed (HTTP #{status}): #{resp_body}"}

      {:error, reason} ->
        {:error, "Token refresh network error: #{inspect(reason)}"}
    end
  rescue
    e -> {:error, "Token refresh error: #{Exception.message(e)}"}
  end

  defp persist_refreshed_tokens(new_tokens) do
    # Re-read current tokens to preserve keys not returned in the refresh
    # response (e.g., scopes, account info).
    credentials_path = ClaudeCode.Utils.SecureStorage.credentials_path()

    merged =
      case File.read(credentials_path) do
        {:ok, content} ->
          case Jason.decode(content) do
            {:ok, existing} -> Map.merge(existing, new_tokens)
            _ -> new_tokens
          end

        _ ->
          new_tokens
      end

    case File.write(credentials_path, Jason.encode!(merged)) do
      :ok ->
        require Logger
        Logger.debug("[OauthRefresh] Tokens refreshed and persisted")
        {:ok, merged}

      {:error, reason} ->
        {:error, "Failed to persist refreshed tokens: #{inspect(reason)}"}
    end
  end
end
