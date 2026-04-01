defmodule ClaudeCode.Utils.UUID do
  use Bitwise
  @moduledoc """
  UUID generation and validation helpers.

  Ported from: src/utils/uuid.ts

  ## Overview

  Provides UUID v4 generation and validation, plus the agent-ID generation
  scheme used throughout Claude Code.

  ## Key Functions

    * `generate/0` — Generates a random UUID v4 string.
    * `validate/1` — Returns the UUID string or `nil` when invalid.
    * `create_agent_id/1` — Generates a prefixed agent ID.
  """

  @uuid_regex ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

  @doc """
  Generates a random UUID v4 string.

  ## Examples

      iex> uuid = ClaudeCode.Utils.UUID.generate()
      iex> String.match?(uuid, ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/)
      true
  """
  @spec generate() :: String.t()
  def generate do
    <<a::32, b::16, _::4, c::12, _::2, d::30, e::48>> = :crypto.strong_rand_bytes(16)

    # Set version 4 bits (0100) and variant bits (10)
    :io_lib.format(
      "~8.16.0b-~4.16.0b-4~3.16.0b-~1.16.0b~2.16.0b-~12.16.0b",
      [a, b, c, (8 + :rand.uniform(4) - 1), d &&& 0x3FFF, e]
    )
    |> IO.chardata_to_string()
  end

  @doc """
  Validates a UUID string.

  Returns the UUID string when valid, or `nil` when the format is incorrect.

  ## Examples

      iex> ClaudeCode.Utils.UUID.validate("550e8400-e29b-41d4-a716-446655440000")
      "550e8400-e29b-41d4-a716-446655440000"

      iex> ClaudeCode.Utils.UUID.validate("not-a-uuid")
      nil
  """
  @spec validate(term()) :: String.t() | nil
  def validate(maybe_uuid) when is_binary(maybe_uuid) do
    if Regex.match?(@uuid_regex, maybe_uuid), do: maybe_uuid, else: nil
  end

  def validate(_), do: nil

  @doc """
  Generates a new agent ID with an optional label prefix.

  ## Format

  `a{label-}{16 hex chars}`

  ## Examples

      iex> id = ClaudeCode.Utils.UUID.create_agent_id()
      iex> String.starts_with?(id, "a")
      true

      iex> id = ClaudeCode.Utils.UUID.create_agent_id("compact")
      iex> String.starts_with?(id, "acompact-")
      true
  """
  @spec create_agent_id(String.t() | nil) :: String.t()
  def create_agent_id(label \\ nil) do
    suffix = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

    if label do
      "a#{label}-#{suffix}"
    else
      "a#{suffix}"
    end
  end
end
