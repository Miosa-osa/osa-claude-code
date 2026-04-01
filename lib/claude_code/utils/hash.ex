defmodule ClaudeCode.Utils.Hash do
  @moduledoc """
  Non-cryptographic and cryptographic hashing utilities.

  Ported from: src/utils/hash.ts

  ## Overview

  Provides deterministic hash functions for change-detection, cache key
  generation, and content comparison.  The Elixir implementation always
  uses `:crypto` from OTP — no Bun-specific APIs are available.

  ## Functions

    * `djb2/1` — Fast djb2 non-cryptographic hash returning a signed 32-bit integer.
    * `hash_content/1` — SHA-256 hex digest of a string (for change detection).
    * `hash_pair/2` — SHA-256 of two strings, separator-disambiguated.
    * `hash_to_hex/1` — Lower-level helper: SHA-256 hex of arbitrary binary.
  """

  use Bitwise

  @doc """
  djb2 string hash — fast non-cryptographic hash returning a signed 32-bit integer.

  Deterministic across runtimes.  Suitable as a fallback when you need
  on-disk-stable output (e.g., cache directory names that must survive runtime
  upgrades).

  ## Examples

      iex> ClaudeCode.Utils.Hash.djb2("hello")
      99162322
  """
  @spec djb2(String.t()) :: integer()
  def djb2(str) when is_binary(str) do
    str
    |> String.to_charlist()
    |> Enum.reduce(0, fn char, hash ->
      # ((hash << 5) - hash + char) | 0  — truncate to signed 32-bit int
      result = (hash <<< 5) - hash + char
      # Simulate JS `| 0`: keep only the low 32 bits as a signed integer
      <<signed::signed-integer-32>> = <<result &&& 0xFFFFFFFF::32>>
      signed
    end)
  end

  @doc """
  Hashes arbitrary string content for change detection using SHA-256.

  Returns a lowercase hex string.  Collision-resistant enough for diff
  detection; NOT cryptographically secure for authentication.

  ## Examples

      iex> is_binary(ClaudeCode.Utils.Hash.hash_content("hello"))
      true
  """
  @spec hash_content(String.t()) :: String.t()
  def hash_content(content) when is_binary(content) do
    :crypto.hash(:sha256, content)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Hashes two strings together without allocating a concatenated temp string.

  Uses SHA-256 with a null-byte separator to naturally disambiguate
  `("ts", "code")` vs `("tsc", "ode")`.

  Returns a lowercase hex string.

  ## Examples

      iex> h1 = ClaudeCode.Utils.Hash.hash_pair("a", "b")
      iex> h2 = ClaudeCode.Utils.Hash.hash_pair("ab", "")
      iex> h1 != h2
      true
  """
  @spec hash_pair(String.t(), String.t()) :: String.t()
  def hash_pair(a, b) when is_binary(a) and is_binary(b) do
    :crypto.hash(:sha256, [a, <<0>>, b])
    |> Base.encode16(case: :lower)
  end

  @doc """
  Returns the lowercase SHA-256 hex digest of an arbitrary binary.

  Low-level helper used by the other functions in this module.
  """
  @spec hash_to_hex(binary()) :: String.t()
  def hash_to_hex(data) when is_binary(data) do
    :crypto.hash(:sha256, data)
    |> Base.encode16(case: :lower)
  end
end
