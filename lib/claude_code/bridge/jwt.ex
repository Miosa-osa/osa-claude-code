defmodule ClaudeCode.Bridge.JWT do
  @moduledoc """
  JWT utilities for bridge session token management.

  ## SECURITY WARNING — NO SIGNATURE VERIFICATION

  This module decodes JWT payloads WITHOUT verifying the cryptographic
  signature. It exists solely to read the `exp` claim for scheduling
  proactive token refreshes. **Never use the decoded payload for
  authentication or authorisation decisions.** Signature verification is
  the server's responsibility.

  To make the restricted intent explicit, prefer `decode_for_scheduling_only/1`
  over the lower-level `decode_payload/1`. Any call-site that passes decoded
  data to an auth gate is a security defect and must be fixed immediately.

  The session-ingress token format uses an `sk-ant-si-` prefix that must be
  stripped before standard JWT parsing. Without stripping, the base64url decode
  of part[1] would include the prefix bytes and produce garbage JSON.
  """

  @session_ingress_prefix "sk-ant-si-"

  @doc """
  Decode the JWT payload for scheduling purposes ONLY — no signature check.

  This is the preferred entry-point for all call-sites that only need to
  inspect the `exp` claim to schedule a token refresh. The name makes the
  restricted intent visible at every call-site.

  Returns `{:ok, payload_map}` or `{:error, reason}`.

  ## SECURITY NOTE

  The returned map is **unverified**. Do not use any claim from this map to
  make authentication or authorisation decisions.
  """
  @spec decode_for_scheduling_only(String.t()) :: {:ok, map()} | {:error, term()}
  def decode_for_scheduling_only(token) when is_binary(token) do
    decode_payload(token)
  end

  @doc """
  Decode the payload segment of a JWT without verifying the signature.

  Strips the `sk-ant-si-` session-ingress prefix if present, splits on `.`,
  base64url-decodes the middle segment, and JSON-parses it.

  Returns `{:ok, payload_map}` or `{:error, reason}`.

  Prefer `decode_for_scheduling_only/1` to make the restricted intent
  explicit at call-sites.
  """
  @spec decode_payload(String.t()) :: {:ok, map()} | {:error, term()}
  def decode_payload(token) when is_binary(token) do
    jwt =
      if String.starts_with?(token, @session_ingress_prefix) do
        String.slice(token, String.length(@session_ingress_prefix)..-1//1)
      else
        token
      end

    case String.split(jwt, ".") do
      [_header, payload_b64, _sig] when byte_size(payload_b64) > 0 ->
        with {:ok, json} <- base64url_decode(payload_b64),
             {:ok, map} <- Jason.decode(json) do
          {:ok, map}
        end

      _ ->
        {:error, :malformed_jwt}
    end
  end

  @doc """
  Extract the `exp` claim (Unix seconds) from a JWT without verifying the
  signature. Returns `{:ok, exp_unix_seconds}` or `{:error, reason}`.

  Used only for computing refresh timing — do not use the result for auth.
  """
  @spec decode_expiry(String.t()) :: {:ok, integer()} | {:error, term()}
  def decode_expiry(token) when is_binary(token) do
    with {:ok, payload} <- decode_payload(token) do
      case Map.get(payload, "exp") do
        exp when is_integer(exp) -> {:ok, exp}
        _ -> {:error, :no_exp_claim}
      end
    end
  end

  @doc """
  Compute how many milliseconds until the token expires, subtracting the
  refresh buffer so we refresh before the token actually expires.

  Returns `{:ok, delay_ms}` where `delay_ms` may be 0 or negative (meaning
  refresh immediately), or `{:error, reason}` if the token is unparseable.
  """
  @spec milliseconds_until_refresh(String.t(), non_neg_integer()) ::
          {:ok, integer()} | {:error, term()}
  def milliseconds_until_refresh(token, refresh_buffer_ms \\ 300_000) do
    with {:ok, exp} <- decode_expiry(token) do
      now_ms = System.system_time(:millisecond)
      delay_ms = exp * 1_000 - now_ms - refresh_buffer_ms
      {:ok, delay_ms}
    end
  end

  # Decodes base64url (RFC 4648 §5) without padding, which JWT omits.
  defp base64url_decode(b64) do
    # Re-pad to a multiple of 4
    padded =
      case rem(byte_size(b64), 4) do
        0 -> b64
        2 -> b64 <> "=="
        3 -> b64 <> "="
        _ -> b64
      end

    # Convert URL-safe chars to standard base64 chars
    standard = String.replace(padded, "-", "+") |> String.replace("_", "/")

    case Base.decode64(standard) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, :base64_decode_failed}
    end
  end
end
