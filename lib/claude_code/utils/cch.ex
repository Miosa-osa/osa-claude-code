defmodule ClaudeCode.Utils.CCH do
  @moduledoc """
  Computes valid `cch=` request signatures for Anthropic API requests.

  The CCH (Claude Code Hash) is an xxHash64-based integrity hash over the
  serialized request body. It gates features like fast mode on the Anthropic
  subscription path.

  ## Algorithm

  1. Build the complete request JSON with `cch=00000` as placeholder
  2. Compute `xxHash64(body_bytes, seed) & 0xFFFFF`
  3. Format as zero-padded 5-character lowercase hex
  4. Replace `cch=00000` with the computed value in the body string

  ## Credits

  Reverse-engineered by @ssslomp. Implementation based on:
  - https://a10k.co/b/reverse-engineering-claude-code-cch.html
  - https://github.com/paoloanzn/free-code/pull/9

  The seed constant was extracted from the compiled Zig native module
  in the official Bun-based Claude Code binary.

  Ported from: src/utils/cch.ts (free-code)
  """

  # The 64-bit seed extracted from the native Zig module in Claude Code's
  # custom Bun runtime. This is the only "secret" — xxHash64 is public.
  @cch_seed 0x6E52736AC806831E

  # Placeholder that gets replaced in the body string
  @placeholder "cch=00000"

  # Mask to reduce 64-bit hash to 20 bits (5 hex chars)
  @mask 0xFFFFF

  @doc """
  Compute the CCH hash for a JSON request body string.

  The body must contain the placeholder `cch=00000` which will be replaced
  with the computed 5-character hex hash.

  Returns the body string with the placeholder replaced.

  ## Example

      iex> body = ~s({"model":"claude-sonnet-4-20250514","cch=00000"})
      iex> signed = ClaudeCode.Utils.CCH.sign_body(body)
      iex> String.contains?(signed, "cch=00000")
      false
  """
  @spec sign_body(String.t()) :: String.t()
  def sign_body(body) when is_binary(body) do
    if String.contains?(body, @placeholder) do
      hash = compute_hash(body)
      String.replace(body, @placeholder, "cch=#{hash}", global: false)
    else
      body
    end
  end

  @doc """
  Compute the raw 5-character CCH hash for the given body bytes.

  The body should contain the `cch=00000` placeholder — the hash is
  computed over the body AS-IS (with the placeholder still present).
  """
  @spec compute_hash(String.t()) :: String.t()
  def compute_hash(body) when is_binary(body) do
    body
    |> XXHash.xxh64(@cch_seed)
    |> Bitwise.band(@mask)
    |> Integer.to_string(16)
    |> String.downcase()
    |> String.pad_leading(5, "0")
  end

  @doc """
  Returns the placeholder string used in request bodies.
  """
  @spec placeholder() :: String.t()
  def placeholder, do: @placeholder

  @doc """
  Check whether a request body contains the CCH placeholder.
  """
  @spec has_placeholder?(String.t()) :: boolean()
  def has_placeholder?(body), do: String.contains?(body, @placeholder)

  @doc """
  Returns the seed value (for diagnostics/debugging).
  """
  @spec seed() :: non_neg_integer()
  def seed, do: @cch_seed
end
