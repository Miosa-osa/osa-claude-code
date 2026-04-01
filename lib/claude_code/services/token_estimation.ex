defmodule ClaudeCode.Services.TokenEstimation do
  @moduledoc """
  Token estimation service.

  Provides two modes of token counting:

  1. **API-based** (`count_tokens_with_api/1`, `count_messages_tokens_with_api/2`) —
     calls the Anthropic `countTokens` API endpoint for precise counts. Falls
     back gracefully on network errors or unsupported providers (Bedrock,
     Vertex). Returns `nil` on failure so callers can fall back to heuristics.

  2. **Heuristic** (`rough_token_count_estimation/1-2`) — a bytes-per-token
     approximation (default: 4 bytes/token). Useful for offline estimates or
     when the API is unavailable. File-type-aware overrides are provided for
     dense formats like JSON (2 bytes/token).

  ## Provider support

  - **Anthropic (first-party)**: uses `beta.messages.countTokens`
  - **Bedrock**: delegates to `CountTokensCommand` via AWS SDK
  - **Vertex**: uses filtered beta headers (some betas cause 400 errors)

  ## Thinking blocks

  When messages contain `thinking` or `redacted_thinking` blocks, the request
  enables thinking mode with a minimal budget (`budget_tokens: 1024`,
  `max_tokens: 2048`) to satisfy the API constraint that `max_tokens > budget_tokens`.

  Ported from: src/services/tokenEstimation.ts
  """

  require Logger

  # ── Constants ─────────────────────────────────────────────────────────────

  # Minimal values for token counting with thinking enabled
  # API constraint: max_tokens must be greater than thinking.budget_tokens
  @token_count_thinking_budget 1024
  @token_count_max_tokens 2048

  # ── Types ─────────────────────────────────────────────────────────────────

  @type message :: %{
          required(:role) => String.t(),
          required(:content) => String.t() | [map()]
        }

  @type content_block :: %{
          required(:type) => String.t(),
          optional(String.t()) => any()
        }

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Count tokens for a single string using the API.

  Returns `{:ok, token_count}` or `{:ok, nil}` if the API is unavailable.
  An empty string returns `{:ok, 0}` immediately without an API call.
  """
  @spec count_tokens_with_api(content :: String.t()) :: {:ok, non_neg_integer() | nil}
  def count_tokens_with_api(""), do: {:ok, 0}

  def count_tokens_with_api(content) when is_binary(content) do
    message = %{role: "user", content: content}
    count_messages_tokens_with_api([message], [])
  end

  @doc """
  Count tokens for a list of messages using the API.

  Returns `{:ok, token_count}` or `{:ok, nil}` if counting failed.
  """
  @spec count_messages_tokens_with_api(
          messages :: [message()],
          tools :: [map()]
        ) :: {:ok, non_neg_integer() | nil}
  def count_messages_tokens_with_api(messages, tools) do
    with_token_count_vcr(messages, tools, fn ->
      try do
        contains_thinking = has_thinking_blocks?(messages)
        provider = get_api_provider()

        case provider do
          "bedrock" ->
            count_tokens_with_bedrock(messages, tools, contains_thinking)

          _ ->
            count_tokens_with_anthropic_api(messages, tools, contains_thinking, provider)
        end
      rescue
        e ->
          Logger.warning("[TokenEstimation] API count failed: #{Exception.message(e)}")
          {:ok, nil}
      end
    end)
  end

  @doc """
  Rough token count estimate using a bytes-per-token ratio.

  Default `bytes_per_token` is 4 (reasonable for English prose and code).
  Use `bytes_per_token_for_file_type/1` to get a type-specific ratio.
  """
  @spec rough_token_count_estimation(content :: String.t(), bytes_per_token :: pos_integer()) ::
          non_neg_integer()
  def rough_token_count_estimation(content, bytes_per_token \\ 4) when is_binary(content) do
    round(byte_size(content) / bytes_per_token)
  end

  @doc """
  Return the bytes-per-token ratio for a given file extension.

  Dense JSON-like formats have more single-character tokens and therefore
  a lower effective ratio (~2 bytes/token vs the default 4).
  """
  @spec bytes_per_token_for_file_type(file_extension :: String.t()) :: 2 | 4
  def bytes_per_token_for_file_type(ext) when is_binary(ext) do
    case ext do
      "json" -> 2
      "jsonl" -> 2
      "jsonc" -> 2
      _ -> 4
    end
  end

  @doc """
  Like `rough_token_count_estimation/1` but uses a file-type-aware ratio.
  """
  @spec rough_token_count_estimation_for_file_type(
          content :: String.t(),
          file_extension :: String.t()
        ) :: non_neg_integer()
  def rough_token_count_estimation_for_file_type(content, file_extension) do
    rough_token_count_estimation(content, bytes_per_token_for_file_type(file_extension))
  end

  @doc """
  Estimate token count for a list of conversation messages.

  Handles text, tool_use, tool_result, image, document, thinking, and
  redacted_thinking blocks. Images and documents are estimated at a fixed
  2000 tokens (matches microCompact's IMAGE_MAX_TOKEN_SIZE).
  """
  @spec rough_token_count_estimation_for_messages(messages :: [map()]) :: non_neg_integer()
  def rough_token_count_estimation_for_messages(messages) do
    Enum.reduce(messages, 0, fn msg, acc ->
      acc + rough_token_count_estimation_for_message(msg)
    end)
  end

  @doc """
  Estimate token count for a single message map.
  """
  @spec rough_token_count_estimation_for_message(message :: map()) :: non_neg_integer()
  def rough_token_count_estimation_for_message(message) do
    type = message[:type] || message["type"]
    content = get_in(message, [:message, :content]) || get_in(message, ["message", "content"])

    if type in ["assistant", "user"] and not is_nil(content) do
      rough_token_count_estimation_for_content(content)
    else
      attachment = message[:attachment] || message["attachment"]

      if type == "attachment" and not is_nil(attachment) do
        rough_token_count_estimation_for_content(attachment[:content] || "")
      else
        0
      end
    end
  end

  # ── Private — token counting ───────────────────────────────────────────────

  defp count_tokens_with_anthropic_api(messages, tools, contains_thinking, provider) do
    client_fn = Application.get_env(:claude_code, :anthropic_client_fn)

    unless is_function(client_fn, 0) do
      Logger.debug("[TokenEstimation] No Anthropic client configured")
      {:ok, nil}
    else
      client = client_fn.()
      model = get_main_loop_model()
      betas = get_model_betas(model)

      filtered_betas =
        if provider == "vertex" do
          filter_vertex_betas(betas)
        else
          betas
        end

      payload =
        %{
          model: normalize_model_for_api(model),
          messages: if(length(messages) > 0, do: messages, else: [%{role: "user", content: "foo"}]),
          tools: if(length(tools) > 0, do: tools, else: nil)
        }
        |> maybe_add_betas(filtered_betas)
        |> maybe_add_thinking(contains_thinking)

      case client.count_tokens(payload) do
        {:ok, %{"input_tokens" => n}} when is_integer(n) -> {:ok, n}
        {:ok, _} -> {:ok, nil}
        {:error, _} -> {:ok, nil}
      end
    end
  end

  defp count_tokens_with_bedrock(messages, tools, contains_thinking) do
    bedrock_fn = Application.get_env(:claude_code, :bedrock_count_tokens_fn)

    unless is_function(bedrock_fn, 3) do
      Logger.debug("[TokenEstimation] No Bedrock count-tokens fn configured")
      {:ok, nil}
    else
      case bedrock_fn.(messages, tools, contains_thinking) do
        {:ok, n} when is_integer(n) -> {:ok, n}
        _ -> {:ok, nil}
      end
    end
  end

  defp has_thinking_blocks?(messages) do
    Enum.any?(messages, fn msg ->
      role = msg[:role] || msg["role"]
      content = msg[:content] || msg["content"]

      role == "assistant" and is_list(content) and
        Enum.any?(content, fn block ->
          is_map(block) and
            (block[:type] || block["type"]) in ["thinking", "redacted_thinking"]
        end)
    end)
  end

  defp maybe_add_betas(payload, []), do: payload
  defp maybe_add_betas(payload, betas), do: Map.put(payload, :betas, betas)

  defp maybe_add_thinking(payload, false), do: payload

  defp maybe_add_thinking(payload, true) do
    Map.merge(payload, %{
      thinking: %{type: "enabled", budget_tokens: @token_count_thinking_budget},
      max_tokens: @token_count_max_tokens
    })
  end

  defp rough_token_count_estimation_for_content(content) do
    cond do
      is_binary(content) ->
        rough_token_count_estimation(content)

      is_list(content) ->
        Enum.reduce(content, 0, fn block, acc ->
          acc + rough_token_count_estimation_for_block(block)
        end)

      true ->
        0
    end
  end

  defp rough_token_count_estimation_for_block(block) when is_binary(block) do
    rough_token_count_estimation(block)
  end

  defp rough_token_count_estimation_for_block(block) when is_map(block) do
    type = block[:type] || block["type"]

    case type do
      "text" ->
        text = block[:text] || block["text"] || ""
        rough_token_count_estimation(text)

      t when t in ["image", "document"] ->
        # Conservative estimate matching microCompact IMAGE_MAX_TOKEN_SIZE
        2000

      "tool_result" ->
        content = block[:content] || block["content"]
        rough_token_count_estimation_for_content(content)

      "tool_use" ->
        name = block[:name] || block["name"] || ""
        input = block[:input] || block["input"] || %{}
        input_str = safe_encode_json(input)
        rough_token_count_estimation(name <> input_str)

      "thinking" ->
        thinking = block[:thinking] || block["thinking"] || ""
        rough_token_count_estimation(thinking)

      "redacted_thinking" ->
        data = block[:data] || block["data"] || ""
        rough_token_count_estimation(data)

      _ ->
        # Fallback: serialize the whole block
        rough_token_count_estimation(safe_encode_json(block))
    end
  end

  defp rough_token_count_estimation_for_block(_), do: 0

  defp safe_encode_json(value) do
    case Jason.encode(value) do
      {:ok, str} -> str
      _ -> inspect(value)
    end
  end

  defp with_token_count_vcr(messages, tools, f) do
    vcr_fn = Application.get_env(:claude_code, :token_count_vcr_fn)

    if is_function(vcr_fn, 3) do
      vcr_fn.(messages, tools, f)
    else
      f.()
    end
  end

  defp get_api_provider do
    Application.get_env(:claude_code, :api_provider, "anthropic")
  end

  defp get_main_loop_model do
    Application.get_env(:claude_code, :main_loop_model, "claude-sonnet-4-5")
  end

  defp get_model_betas(_model) do
    Application.get_env(:claude_code, :model_betas, [])
  end

  defp filter_vertex_betas(betas) do
    allowed = Application.get_env(:claude_code, :vertex_count_tokens_allowed_betas, MapSet.new())

    if MapSet.size(allowed) > 0 do
      Enum.filter(betas, &MapSet.member?(allowed, &1))
    else
      betas
    end
  end

  defp normalize_model_for_api(model), do: model
end
