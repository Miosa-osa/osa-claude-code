defmodule ClaudeCode.Services.API.Billing do
  @moduledoc """
  Billing header and client attestation utilities.

  Ported from: not-claude-code-emulator request-transformer.ts
  and cc-gateway rewriter.ts

  ## The cch= Signature (Reverse-Engineered)

  The `cch=` field in `x-anthropic-billing-header` is an xxHash64-based
  integrity hash over the serialized request body. It gates features like
  fast mode on the Anthropic subscription path.

  Algorithm (cracked by @ssslomp — https://a10k.co/b/reverse-engineering-claude-code-cch.html):

      1. Serialize request body as JSON with `cch=00000` placeholder
      2. hash = xxHash64(body_bytes, seed=0x6E52736AC806831E) & 0xFFFFF
      3. Format as 5-char zero-padded lowercase hex
      4. Replace `cch=00000` with `cch=<hash>` in the body

  See `ClaudeCode.Utils.CCH` for the implementation.

  ## Cache Control Limit

  Anthropic caps cache_control blocks at 4 per request. Exceeding this
  causes a 400 error. We enforce this automatically.
  """

  @max_cache_control_blocks 4

  @doc """
  Compute the cch= billing hash for a request body string.

  Delegates to `ClaudeCode.Utils.CCH.compute_hash/1` which implements
  the real xxHash64-based algorithm.

  The body must contain the `cch=00000` placeholder.
  """
  @spec compute_cch(String.t()) :: String.t()
  def compute_cch(body) do
    ClaudeCode.Utils.CCH.compute_hash(body)
  end

  @doc """
  Sign a request body by replacing the `cch=00000` placeholder with
  the computed hash. Returns the body with the real cch value.
  """
  @spec sign_body(String.t()) :: String.t()
  def sign_body(body) do
    ClaudeCode.Utils.CCH.sign_body(body)
  end

  @doc """
  Build the x-anthropic-billing-header value.
  """
  @spec billing_header(String.t(), String.t()) :: String.t()
  def billing_header(version, fingerprint) do
    "cc_version=#{version}.#{fingerprint}"
  end

  @doc """
  Normalize a billing header by replacing the fingerprint suffix with zeros.
  Used by the privacy gateway to prevent client fingerprinting.
  """
  @spec normalize_billing_header(String.t()) :: String.t()
  def normalize_billing_header(header) do
    Regex.replace(~r/cc_version=([\d.]+)\.[a-f0-9]{3}/, header, "cc_version=\\1.000")
  end

  @doc """
  Enforce the cache_control block limit on messages.

  Anthropic allows at most #{@max_cache_control_blocks} cache_control
  blocks per request. We keep the last N blocks (most recent = most valuable
  for cache hits) and strip cache_control from earlier messages.
  """
  @spec enforce_cache_control_limit([map()]) :: [map()]
  def enforce_cache_control_limit(messages) do
    # Count cache_control blocks across all messages
    {blocks_with_indices, _} =
      messages
      |> Enum.with_index()
      |> Enum.flat_map(fn {msg, msg_idx} ->
        content = msg["content"] || msg[:content] || []

        case content do
          blocks when is_list(blocks) ->
            blocks
            |> Enum.with_index()
            |> Enum.filter(fn {block, _} ->
              Map.has_key?(block, "cache_control") or Map.has_key?(block, :cache_control)
            end)
            |> Enum.map(fn {_block, block_idx} -> {msg_idx, block_idx} end)

          _ ->
            []
        end
      end)
      |> Enum.split(-@max_cache_control_blocks)

    # Remove cache_control from blocks that exceed the limit
    indices_to_strip = MapSet.new(blocks_with_indices)

    messages
    |> Enum.with_index()
    |> Enum.map(fn {msg, msg_idx} ->
      content = msg["content"] || msg[:content] || []

      case content do
        blocks when is_list(blocks) ->
          updated =
            blocks
            |> Enum.with_index()
            |> Enum.map(fn {block, block_idx} ->
              if MapSet.member?(indices_to_strip, {msg_idx, block_idx}) do
                block
                |> Map.delete("cache_control")
                |> Map.delete(:cache_control)
              else
                block
              end
            end)

          Map.put(msg, :content, updated)

        _ ->
          msg
      end
    end)
  end

  @doc """
  Parse model:thinking-spec syntax.

  Supports:
  - "claude-sonnet-4-6:high" → {model, budget_tokens: 32_000}
  - "claude-sonnet-4-6:medium" → {model, budget_tokens: 16_000}
  - "claude-sonnet-4-6:low" → {model, budget_tokens: 8_000}
  - "claude-sonnet-4-6:16000" → {model, budget_tokens: 16_000}
  - "claude-sonnet-4-6" → {model, nil}
  """
  @spec parse_model_thinking_spec(String.t()) ::
          {String.t(), pos_integer() | nil}
  def parse_model_thinking_spec(model_string) do
    case String.split(model_string, ":", parts: 2) do
      [model, "high"] -> {model, 32_000}
      [model, "medium"] -> {model, 16_000}
      [model, "low"] -> {model, 8_000}
      [model, budget_str] ->
        case Integer.parse(budget_str) do
          {budget, ""} -> {model, budget}
          _ -> {model_string, nil}
        end
      [model] -> {model, nil}
    end
  end

  @doc """
  Normalize tool names — handle PascalCase responses from API.

  The Anthropic API sometimes returns tool names in PascalCase
  even when they were sent in snake_case. This normalizes both directions.
  """
  @spec normalize_tool_name(String.t()) :: String.t()
  def normalize_tool_name(name) do
    # Convert PascalCase to snake_case
    name
    |> String.replace(~r/([A-Z]+)([A-Z][a-z])/, "\\1_\\2")
    |> String.replace(~r/([a-z\d])([A-Z])/, "\\1_\\2")
    |> String.downcase()
  end
end
