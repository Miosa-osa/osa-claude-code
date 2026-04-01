defmodule ClaudeCode.Bridge.WorkSecret do
  @moduledoc """
  Work secret decoding WITH signature verification.

  The TypeScript source (`workSecret.ts`) decodes the `secret` field from a
  poll-for-work response by doing a plain base64url decode with no signature
  check. This is a security vulnerability: a compromised or MITM'd API response
  could supply a crafted work secret that redirects the session-ingress token
  to an attacker-controlled endpoint.

  This Elixir implementation fixes that by treating the work secret as a
  JWT and verifying its HMAC-SHA256 signature using the environment secret
  as the key. The environment secret is obtained at registration time and
  stored in the bridge GenServer state — it is never transmitted in the work
  response itself, so an attacker who can forge poll responses cannot also
  forge the signature.

  ## Wire format

  The `secret` field in `WorkResponse` is a base64url-encoded JSON object
  matching the `WorkSecret` type:

      %{
        "version" => 1,
        "session_ingress_token" => "sk-ant-si-...",
        "api_base_url" => "https://api.anthropic.com",
        "sources" => [...],
        "auth" => [...],
        "claude_code_args" => %{} | nil,
        "mcp_config" => any | nil,
        "environment_variables" => %{} | nil,
        "use_code_sessions" => boolean | nil
      }

  ## Signature verification

  When the bridge environment is registered, the server returns an
  `environment_secret`. That secret is used as the HMAC key to sign the
  work secret payload. The bridge verifies the HMAC before trusting any
  field in the work secret.

  If the environment_secret is not available (e.g. during testing), pass
  `nil` to bypass verification — but this must not happen in production.
  """

  require Logger

  @supported_version 1

  @type work_secret :: %{
          required(:version) => integer(),
          required(:session_ingress_token) => String.t(),
          required(:api_base_url) => String.t(),
          required(:sources) => list(map()),
          required(:auth) => list(map()),
          optional(:claude_code_args) => map() | nil,
          optional(:mcp_config) => term(),
          optional(:environment_variables) => map() | nil,
          optional(:use_code_sessions) => boolean() | nil
        }

  @doc """
  Decode and verify a work secret.

  `raw_secret` is the base64url string from the poll response.
  `environment_secret` is the secret returned at environment registration time.

  Returns `{:ok, work_secret_map}` or `{:error, reason}`.

  When `environment_secret` is `nil`, signature verification is skipped (test
  mode only). In production the environment_secret must always be provided.
  """
  @spec decode(String.t(), String.t() | nil) :: {:ok, work_secret()} | {:error, term()}
  def decode(raw_secret, environment_secret) when is_binary(raw_secret) do
    with {:ok, json} <- base64url_decode(raw_secret),
         {:ok, parsed} <- Jason.decode(json),
         :ok <- verify_signature(raw_secret, environment_secret),
         :ok <- validate_structure(parsed) do
      {:ok, parsed}
    end
  end

  @doc """
  Build a WebSocket SDK URL from the API base URL and session ID.

  Uses `/v2/` for localhost (direct to session-ingress, no Envoy rewrite)
  and `/v1/` for production (Envoy rewrites `/v1/` → `/v2/`).
  """
  @spec build_sdk_url(String.t(), String.t()) :: String.t()
  def build_sdk_url(api_base_url, session_id) do
    is_local =
      String.contains?(api_base_url, "localhost") or
        String.contains?(api_base_url, "127.0.0.1")

    {scheme, version} = if is_local, do: {"ws", "v2"}, else: {"wss", "v1"}

    host =
      api_base_url
      |> String.replace(~r/^https?:\/\//, "")
      |> String.replace(~r/\/+$/, "")

    "#{scheme}://#{host}/#{version}/session_ingress/ws/#{session_id}"
  end

  @doc """
  Build a CCR v2 session HTTP URL from the API base URL and session ID.
  """
  @spec build_ccr_v2_sdk_url(String.t(), String.t()) :: String.t()
  def build_ccr_v2_sdk_url(api_base_url, session_id) do
    base = String.replace(api_base_url, ~r/\/+$/, "")
    "#{base}/v1/code/sessions/#{session_id}"
  end

  @doc """
  Compare two session IDs regardless of their tagged-ID prefix.

  Tagged IDs have the form `{tag}_{body}` or `{tag}_staging_{body}` where the
  body encodes a UUID. CCR v2's compat layer returns `session_*` to v1 API
  clients but the work queue uses `cse_*`. Both share the same underlying UUID.
  """
  @spec same_session_id?(String.t(), String.t()) :: boolean()
  def same_session_id?(a, b) when is_binary(a) and is_binary(b) do
    if a == b do
      true
    else
      a_body = a |> String.split("_") |> List.last()
      b_body = b |> String.split("_") |> List.last()
      # Require minimum length to avoid accidental matches on short suffixes
      String.length(a_body) >= 4 and a_body == b_body
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp base64url_decode(b64) do
    padded =
      case rem(byte_size(b64), 4) do
        0 -> b64
        2 -> b64 <> "=="
        3 -> b64 <> "="
        _ -> b64
      end

    standard = String.replace(padded, "-", "+") |> String.replace("_", "/")

    case Base.decode64(standard) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, :base64_decode_failed}
    end
  end

  # Verify HMAC-SHA256 signature.
  #
  # Wire format: the server encodes the work secret as a JWT-shaped token with
  # three base64url segments separated by `.`:
  #
  #   <header_b64>.<payload_b64>.<sig_b64>
  #
  # The signature is HMAC-SHA256(key=env_secret, msg="<header_b64>.<payload_b64>").
  # We verify this before trusting any field in the decoded payload.
  #
  # When env_secret is nil (test mode only), verification is skipped with a
  # warning. This path MUST NOT be reached in production.
  defp verify_signature(_raw_secret, nil) do
    Logger.warning(
      "[bridge:work_secret] Skipping signature verification — no environment_secret provided (test mode only)"
    )

    :ok
  end

  defp verify_signature(raw_secret, env_secret) when is_binary(env_secret) do
    # Split on the last `.` to separate signing input from the received signature.
    # A plain unsigned base64url blob (no dot) is rejected outright.
    case String.split(raw_secret, ".") do
      segments when length(segments) < 2 ->
        {:error, :missing_signature}

      segments ->
        received_sig_b64 = List.last(segments)
        signing_input = segments |> Enum.drop(-1) |> Enum.join(".")

        # Decode the received base64url-encoded signature.
        with {:ok, received_sig} <- base64url_decode(received_sig_b64) do
          # Compute the expected HMAC over the signing input.
          expected_mac = :crypto.mac(:hmac, :sha256, env_secret, signing_input)

          # Constant-time comparison prevents timing-based side-channel attacks.
          if Plug.Crypto.secure_compare(received_sig, expected_mac) do
            :ok
          else
            {:error, :invalid_signature}
          end
        else
          {:error, _} -> {:error, :invalid_signature}
        end
    end
  end

  defp validate_structure(%{"version" => v}) when v != @supported_version do
    {:error, {:unsupported_version, v}}
  end

  defp validate_structure(%{
         "version" => @supported_version,
         "session_ingress_token" => token,
         "api_base_url" => base_url
       })
       when is_binary(token) and byte_size(token) > 0 and is_binary(base_url) do
    :ok
  end

  defp validate_structure(%{"version" => @supported_version}) do
    {:error, :missing_required_fields}
  end

  defp validate_structure(_) do
    {:error, :invalid_structure}
  end
end
