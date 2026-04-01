defmodule ClaudeCode.Bridge.DebugUtils do
  @moduledoc """
  Shared debug/logging utilities for the bridge.

  Ported from: src/bridge/debugUtils.ts

  Provides:
  - Secret redaction for log output
  - Truncation of large debug bodies
  - HTTP error detail extraction
  - Bridge-skip log helper
  """

  @debug_msg_limit 2_000

  @secret_field_names ~w[
    session_ingress_token
    environment_secret
    access_token
    secret
    token
  ]

  @redact_min_length 16

  # Compile a single regex from the field list for efficiency
  fields_pattern = Enum.join(@secret_field_names, "|")
  @secret_pattern ~r/"(#{fields_pattern})"\s*:\s*"([^"]*)"/

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Redact secret field values in a JSON string.

  Keeps the first 8 chars and last 4 chars of long values; replaces short
  values with `[REDACTED]`.
  """
  @spec redact_secrets(String.t()) :: String.t()
  def redact_secrets(s) do
    Regex.replace(@secret_pattern, s, fn full_match, field, value ->
      _ = full_match
      if String.length(value) < @redact_min_length do
        ~s("#{field}":"[REDACTED]")
      else
        redacted = String.slice(value, 0, 8) <> "..." <> String.slice(value, -4, 4)
        ~s("#{field}":"#{redacted}")
      end
    end)
  end

  @doc "Truncate a string for debug logging, collapsing newlines."
  @spec debug_truncate(String.t()) :: String.t()
  def debug_truncate(s) do
    flat = String.replace(s, "\n", "\\n")

    if String.length(flat) <= @debug_msg_limit do
      flat
    else
      String.slice(flat, 0, @debug_msg_limit) <> "... (#{String.length(flat)} chars)"
    end
  end

  @doc "Truncate a JSON-serialisable value for debug logging."
  @spec debug_body(any()) :: String.t()
  def debug_body(data) do
    raw = if is_binary(data), do: data, else: Jason.encode!(data)
    s = redact_secrets(raw)

    if String.length(s) <= @debug_msg_limit do
      s
    else
      String.slice(s, 0, @debug_msg_limit) <> "... (#{String.length(s)} chars)"
    end
  end

  @doc """
  Pull a human-readable message out of an API error response body.

  Checks `body["message"]` first, then `body["error"]["message"]`.
  """
  @spec extract_error_detail(any()) :: String.t() | nil
  def extract_error_detail(body) when is_map(body) do
    cond do
      is_binary(body["message"]) ->
        body["message"]

      is_map(body["error"]) and is_binary(body["error"]["message"]) ->
        body["error"]["message"]

      true ->
        nil
    end
  end

  def extract_error_detail(_), do: nil

  @doc """
  Extract the HTTP status code from an error response, if available.

  Returns `nil` for non-HTTP errors (e.g. network failures).
  """
  @spec extract_http_status(any()) :: non_neg_integer() | nil
  def extract_http_status({:error, {:http_error, status}}) when is_integer(status), do: status
  def extract_http_status({:error, {:fatal, status, _, _}}) when is_integer(status), do: status
  def extract_http_status(_), do: nil

  @doc """
  Log a bridge init skip — debug message + `tengu_bridge_repl_skipped`
  analytics event.
  """
  @spec log_bridge_skip(String.t(), String.t() | nil, boolean() | nil) :: :ok
  def log_bridge_skip(reason, debug_msg \\ nil, v2 \\ nil) do
    if debug_msg do
      require Logger
      Logger.debug(debug_msg)
    end

    metadata = %{reason: reason}

    metadata =
      if v2 != nil do
        Map.put(metadata, :v2, v2)
      else
        metadata
      end

    ClaudeCode.Analytics.log_event("tengu_bridge_repl_skipped", metadata)
    :ok
  end
end
