defmodule ClaudeCode.Services.OAuth.CodexClient do
  @moduledoc """
  OAuth 2.0 PKCE client for OpenAI Codex authentication.

  Implements the complete Codex login flow against `auth.openai.com`, which is
  entirely separate from the Anthropic OAuth flow in
  `ClaudeCode.Services.OAuth.Client`.

  ## Public interface

  - `build_auth_url/0` — generate a PKCE pair + state and construct the
    OpenAI authorization URL
  - `exchange_code_for_tokens/1` — exchange an authorization code for tokens
  - `refresh_token/2` — refresh an expired access token
  - `extract_account_id/1` — pull the ChatGPT account ID out of the JWT
  - `token_expired?/1` — check whether an access token needs refreshing

  ## PKCE flow overview

  ```
  1. build_auth_url/0         → {url, verifier, state}
  2. AuthCodeListener         → listen on port 1455 for the redirect
  3. exchange_code_for_tokens/1 → POST to auth.openai.com/oauth/token
  4. extract_account_id/1     → read chatgpt_account_id from JWT payload
  ```

  ## Fixed callback port

  OpenAI's registered redirect URI for Codex CLI tools is:
  `http://localhost:1455/auth/callback`

  Port 1455 is **not** OS-assigned — it is hardcoded in OpenAI's OAuth
  app registration and cannot be changed.

  ## Token format

  The OpenAI token endpoint uses `application/x-www-form-urlencoded` for
  both the code exchange and the refresh grant (unlike the Anthropic endpoint
  which uses JSON).

  ## JWT account ID extraction

  The access token is a standard JWT. The ChatGPT account ID lives at:
  `payload["https://api.openai.com/auth"].chatgpt_account_id`

  Signature verification is **not** performed here — the decoded payload is
  used only to read the account ID for storage purposes.

  Ported from: src/services/oauth/codex-client.ts,
               src/constants/codex-oauth.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Constants ────────────────────────────────────────────────────────────────

  @client_id "app_EMoamEEZ73f0CkXaXp7hrann"
  @authorize_url "https://auth.openai.com/oauth/authorize"
  @token_url "https://auth.openai.com/oauth/token"
  @callback_port 1455
  @callback_path "/auth/callback"
  @redirect_uri "http://localhost:#{@callback_port}#{@callback_path}"
  @scopes "openid profile email offline_access"

  # JWT claim namespace where OpenAI places chatgpt_account_id.
  @jwt_auth_claim "https://api.openai.com/auth"

  @token_expiry_buffer_ms 5 * 60 * 1_000
  @http_timeout_ms 15_000

  # ── Types ─────────────────────────────────────────────────────────────────────

  @type codex_tokens :: %{
          required(:access_token) => String.t(),
          required(:refresh_token) => String.t(),
          required(:expires_at) => integer(),
          required(:account_id) => String.t()
        }

  @type auth_url_result :: %{
          required(:url) => String.t(),
          required(:verifier) => String.t(),
          required(:state) => String.t()
        }

  # ── PKCE helpers ──────────────────────────────────────────────────────────────

  @doc """
  Generate a PKCE verifier/challenge pair.

  Returns `%{verifier: base64url_string, challenge: base64url_string}`.
  """
  @spec generate_pkce_pair() :: %{verifier: String.t(), challenge: String.t()}
  def generate_pkce_pair do
    verifier =
      :crypto.strong_rand_bytes(32)
      |> Base.url_encode64(padding: false)

    challenge =
      :crypto.hash(:sha256, verifier)
      |> Base.url_encode64(padding: false)

    %{verifier: verifier, challenge: challenge}
  end

  @doc """
  Generate a cryptographically-random state parameter for CSRF protection.
  """
  @spec generate_state() :: String.t()
  def generate_state do
    :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
  end

  # ── Auth URL ──────────────────────────────────────────────────────────────────

  @doc """
  Build the OpenAI Codex authorization URL with PKCE parameters.

  Generates a fresh PKCE pair and state inline, returning all three values
  so the caller can store the verifier and state for the subsequent token
  exchange and CSRF check.

  OpenAI-specific query parameters that match the Codex CLI registration:
  - `id_token_add_organizations=true`
  - `codex_cli_simplified_flow=true`
  - `originator=free-code`

  Returns `%{url: String.t(), verifier: String.t(), state: String.t()}`.
  """
  @spec build_auth_url() :: auth_url_result()
  def build_auth_url do
    %{verifier: verifier, challenge: challenge} = generate_pkce_pair()
    state = generate_state()

    params = %{
      "response_type" => "code",
      "client_id" => client_id(),
      "redirect_uri" => redirect_uri(),
      "scope" => @scopes,
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "state" => state,
      "id_token_add_organizations" => "true",
      "codex_cli_simplified_flow" => "true",
      "originator" => "free-code"
    }

    url = "#{authorize_url()}?#{URI.encode_query(params)}"
    %{url: url, verifier: verifier, state: state}
  end

  # ── Token exchange ────────────────────────────────────────────────────────────

  @doc """
  Exchange an authorization code for access + refresh tokens.

  Expects a map with `:code` and `:verifier`. The redirect URI is always
  the fixed `http://localhost:1455/auth/callback`.

  Returns `{:ok, codex_tokens()}` or `{:error, reason}`.
  """
  @spec exchange_code_for_tokens(%{
          required(:code) => String.t(),
          required(:verifier) => String.t()
        }) :: {:ok, codex_tokens()} | {:error, String.t()}
  def exchange_code_for_tokens(%{code: code, verifier: verifier}) do
    body_params = %{
      "grant_type" => "authorization_code",
      "client_id" => client_id(),
      "code" => code,
      "code_verifier" => verifier,
      "redirect_uri" => redirect_uri()
    }

    case post_token(body_params) do
      {:ok, %{access: access, refresh: refresh, expires_at: expires_at}} ->
        case extract_account_id(access) do
          {:ok, account_id} ->
            Analytics.log_event("tengu_oauth_codex_token_exchange_success", %{})

            tokens = %{
              access_token: access,
              refresh_token: refresh,
              expires_at: expires_at,
              account_id: account_id
            }

            {:ok, tokens}

          {:error, reason} ->
            {:error, "Failed to extract account ID from Codex token: #{reason}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── Token refresh ─────────────────────────────────────────────────────────────

  @doc """
  Refresh an expired Codex access token.

  Returns `{:ok, codex_tokens()}` on success, `{:error, reason}` on failure.
  The `:account_id` in the returned tokens is re-extracted from the new JWT.
  """
  @spec refresh_token(refresh_token :: String.t(), opts :: keyword()) ::
          {:ok, codex_tokens()} | {:error, String.t()}
  def refresh_token(refresh_token, _opts \\ []) do
    body_params = %{
      "grant_type" => "refresh_token",
      "refresh_token" => refresh_token,
      "client_id" => client_id()
    }

    case post_token(body_params) do
      {:ok, %{access: access, refresh: new_refresh, expires_at: expires_at}} ->
        case extract_account_id(access) do
          {:ok, account_id} ->
            Analytics.log_event("tengu_oauth_codex_token_refresh_success", %{})

            tokens = %{
              access_token: access,
              refresh_token: new_refresh,
              expires_at: expires_at,
              account_id: account_id
            }

            {:ok, tokens}

          {:error, reason} ->
            {:error, "Failed to extract account ID from refreshed Codex token: #{reason}"}
        end

      {:error, reason} ->
        Analytics.log_event("tengu_oauth_codex_token_refresh_failure", %{})
        {:error, reason}
    end
  end

  # ── Token expiry ──────────────────────────────────────────────────────────────

  @doc """
  Return `true` if the access token expires within the 5-minute buffer window.

  A `nil` `expires_at` is treated as non-expired to avoid spurious refreshes
  when the value is not yet known.
  """
  @spec token_expired?(expires_at :: integer() | nil) :: boolean()
  def token_expired?(nil), do: false

  def token_expired?(expires_at) do
    now = System.system_time(:millisecond)
    now + @token_expiry_buffer_ms >= expires_at
  end

  # ── JWT account ID extraction ─────────────────────────────────────────────────

  @doc """
  Extract the ChatGPT account ID from an OpenAI access token JWT.

  The account ID lives at:
  `payload["https://api.openai.com/auth"].chatgpt_account_id`

  Signature verification is **not** performed — the decoded payload is only
  used to read the account ID for config storage purposes.

  Returns `{:ok, account_id}` or `{:error, reason}`.
  """
  @spec extract_account_id(access_token :: String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def extract_account_id(access_token) when is_binary(access_token) do
    with {:ok, payload} <- decode_jwt_payload(access_token),
         {:ok, auth_claim} <- get_auth_claim(payload),
         {:ok, account_id} <- get_chatgpt_account_id(auth_claim) do
      {:ok, account_id}
    end
  end

  # ── Callback server config ────────────────────────────────────────────────────

  @doc "Return the fixed callback port (1455) required by OpenAI's registered redirect URI."
  @spec callback_port() :: non_neg_integer()
  def callback_port, do: @callback_port

  @doc "Return the fixed callback path (/auth/callback)."
  @spec callback_path() :: String.t()
  def callback_path, do: @callback_path

  # ── Private ───────────────────────────────────────────────────────────────────

  # POST to the OpenAI token endpoint with form-encoded body.
  # OpenAI's token endpoint requires application/x-www-form-urlencoded,
  # unlike the Anthropic endpoint which uses JSON.
  @spec post_token(map()) ::
          {:ok, %{access: String.t(), refresh: String.t(), expires_at: integer()}}
          | {:error, String.t()}
  defp post_token(body_params) do
    encoded_body = URI.encode_query(body_params)

    headers = [
      {"content-type", "application/x-www-form-urlencoded"},
      {"accept", "application/json"}
    ]

    case Req.post(token_url(),
           body: encoded_body,
           headers: headers,
           receive_timeout: @http_timeout_ms
         ) do
      {:ok, %{status: 200, body: data}} ->
        parse_token_response(data)

      {:ok, %{status: 401}} ->
        {:error, "Codex authentication failed: invalid or expired authorization code"}

      {:ok, %{status: status, body: body}} ->
        {:error, "Codex token endpoint failed (#{status}): #{inspect(body)}"}

      {:error, reason} ->
        {:error, "HTTP error contacting Codex token endpoint: #{inspect(reason)}"}
    end
  end

  @spec parse_token_response(map() | term()) ::
          {:ok, %{access: String.t(), refresh: String.t(), expires_at: integer()}}
          | {:error, String.t()}
  defp parse_token_response(%{
         "access_token" => access,
         "refresh_token" => refresh,
         "expires_in" => expires_in
       })
       when is_binary(access) and is_binary(refresh) and is_integer(expires_in) do
    expires_at = System.system_time(:millisecond) + expires_in * 1_000
    {:ok, %{access: access, refresh: refresh, expires_at: expires_at}}
  end

  defp parse_token_response(body) do
    {:error, "Codex token response missing required fields: #{inspect(body)}"}
  end

  # Decode the payload segment of a JWT without verifying the signature.
  # Splits on ".", base64url-decodes the middle segment, and JSON-parses it.
  @spec decode_jwt_payload(String.t()) :: {:ok, map()} | {:error, String.t()}
  defp decode_jwt_payload(token) do
    case String.split(token, ".") do
      [_header, payload_b64, _sig] when byte_size(payload_b64) > 0 ->
        case Base.url_decode64(payload_b64, padding: false) do
          {:ok, json_bytes} ->
            case Jason.decode(json_bytes) do
              {:ok, map} when is_map(map) -> {:ok, map}
              {:error, _} -> {:error, "JWT payload is not valid JSON"}
            end

          :error ->
            # Some JWTs use standard base64 — fall back before giving up.
            case Base.decode64(payload_b64, padding: false) do
              {:ok, json_bytes} ->
                case Jason.decode(json_bytes) do
                  {:ok, map} when is_map(map) -> {:ok, map}
                  {:error, _} -> {:error, "JWT payload is not valid JSON"}
                end

              :error ->
                {:error, "JWT payload base64 decoding failed"}
            end
        end

      _ ->
        {:error, "Token is not a valid 3-part JWT"}
    end
  end

  @spec get_auth_claim(map()) :: {:ok, map()} | {:error, String.t()}
  defp get_auth_claim(payload) do
    case Map.get(payload, @jwt_auth_claim) do
      claim when is_map(claim) ->
        {:ok, claim}

      nil ->
        {:error, "JWT payload missing '#{@jwt_auth_claim}' claim"}

      other ->
        {:error, "JWT '#{@jwt_auth_claim}' claim has unexpected type: #{inspect(other)}"}
    end
  end

  @spec get_chatgpt_account_id(map()) :: {:ok, String.t()} | {:error, String.t()}
  defp get_chatgpt_account_id(auth_claim) do
    case Map.get(auth_claim, "chatgpt_account_id") do
      id when is_binary(id) and byte_size(id) > 0 ->
        {:ok, id}

      nil ->
        {:error, "Auth claim missing 'chatgpt_account_id' field"}

      _ ->
        {:error, "Auth claim 'chatgpt_account_id' is empty or not a string"}
    end
  end

  # ── Endpoint config (overridable via application env) ─────────────────────────

  defp codex_config, do: Application.get_env(:claude_code, :codex_oauth, %{})

  defp client_id do
    Map.get(codex_config(), :client_id, @client_id)
  end

  defp authorize_url do
    Map.get(codex_config(), :authorize_url, @authorize_url)
  end

  defp token_url do
    Map.get(codex_config(), :token_url, @token_url)
  end

  defp redirect_uri do
    Map.get(codex_config(), :redirect_uri, @redirect_uri)
  end
end
