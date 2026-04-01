defmodule ClaudeCode.Services.API.Auth do
  @moduledoc """
  Authentication handling for the Anthropic API.

  Supports:
  - API key authentication (x-api-key header)
  - OAuth bearer token authentication (Authorization: Bearer)
  - Custom headers via ANTHROPIC_CUSTOM_HEADERS environment variable

  Ported from: src/services/api/client.ts
  """

  require Logger

  @type auth_type :: :api_key | :oauth | :none

  @type t :: %__MODULE__{
          type: auth_type(),
          token: String.t() | nil,
          custom_headers: map()
        }

  defstruct type: :none, token: nil, custom_headers: %{}

  @doc """
  Build auth struct from environment. Checks in order:
  1. ANTHROPIC_AUTH_TOKEN (bearer token override)
  2. ANTHROPIC_API_KEY (API key)
  3. Returns :none if neither is set.
  """
  @spec from_env() :: t()
  def from_env do
    custom = parse_custom_headers()

    cond do
      bearer = System.get_env("ANTHROPIC_AUTH_TOKEN") ->
        %__MODULE__{type: :oauth, token: bearer, custom_headers: custom}

      api_key = System.get_env("ANTHROPIC_API_KEY") ->
        %__MODULE__{type: :api_key, token: api_key, custom_headers: custom}

      true ->
        %__MODULE__{type: :none, token: nil, custom_headers: custom}
    end
  end

  @doc """
  Build auth struct from an explicit API key string.
  """
  @spec from_api_key(String.t()) :: t()
  def from_api_key(api_key) when is_binary(api_key) do
    %__MODULE__{type: :api_key, token: api_key, custom_headers: parse_custom_headers()}
  end

  @doc """
  Build auth struct from an explicit OAuth bearer token.
  """
  @spec from_oauth_token(String.t()) :: t()
  def from_oauth_token(token) when is_binary(token) do
    %__MODULE__{type: :oauth, token: token, custom_headers: parse_custom_headers()}
  end

  @doc """
  Detect auth type from a token string. OAuth tokens are typically longer JWTs;
  API keys start with "sk-ant-".
  """
  @spec detect_type(String.t()) :: auth_type()
  def detect_type("sk-ant-" <> _), do: :api_key
  def detect_type(token) when byte_size(token) > 100, do: :oauth
  def detect_type(_), do: :api_key

  @doc """
  Convert an auth struct to Req-compatible headers.
  Returns a keyword list suitable for `Req.new(headers: ...)`.
  """
  @spec to_headers(t()) :: [{String.t(), String.t()}]
  def to_headers(%__MODULE__{type: :api_key, token: token, custom_headers: custom})
      when is_binary(token) do
    base = [{"x-api-key", token}, {"anthropic-version", api_version()}]
    merge_custom(base, custom)
  end

  def to_headers(%__MODULE__{type: :oauth, token: token, custom_headers: custom})
      when is_binary(token) do
    base = [{"Authorization", "Bearer #{token}"}, {"anthropic-version", api_version()}]
    merge_custom(base, custom)
  end

  def to_headers(%__MODULE__{custom_headers: custom}) do
    base = [{"anthropic-version", api_version()}]
    merge_custom(base, custom)
  end

  @doc """
  Returns true if the auth struct has a usable token.
  """
  @spec valid?(t()) :: boolean()
  def valid?(%__MODULE__{type: :none}), do: false
  def valid?(%__MODULE__{token: nil}), do: false
  def valid?(%__MODULE__{token: ""}), do: false
  def valid?(%__MODULE__{}), do: true

  # Parse ANTHROPIC_CUSTOM_HEADERS environment variable.
  # Format: "Name: Value\nName2: Value2" (curl-style, newline-separated).
  @spec parse_custom_headers() :: map()
  defp parse_custom_headers do
    case System.get_env("ANTHROPIC_CUSTOM_HEADERS") do
      nil ->
        %{}

      raw ->
        raw
        |> String.split(~r/\r?\n/)
        |> Enum.reduce(%{}, fn line, acc ->
          line = String.trim(line)

          case String.split(line, ":", parts: 2) do
            [name, value] when name != "" ->
              Map.put(acc, String.trim(name), String.trim(value))

            _ ->
              acc
          end
        end)
    end
  end

  @spec merge_custom([{String.t(), String.t()}], map()) :: [{String.t(), String.t()}]
  defp merge_custom(base, custom) when map_size(custom) == 0, do: base

  defp merge_custom(base, custom) do
    custom_list = Enum.map(custom, fn {k, v} -> {k, v} end)
    base ++ custom_list
  end

  @spec api_version() :: String.t()
  defp api_version, do: "2023-06-01"
end
