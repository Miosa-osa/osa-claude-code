defmodule ClaudeCode.Services.API.Streaming do
  @moduledoc """
  SSE (Server-Sent Events) stream parser for the Anthropic messages API.

  Handles parsing of `text/event-stream` responses and accumulates SSE events
  into complete content blocks. Supports all block types:
  - text blocks (text_delta)
  - thinking blocks (thinking_delta, signature_delta)
  - tool_use blocks (input_json_delta — JSON is accumulated as a raw string
    then decoded on content_block_stop)
  - redacted_thinking blocks (pass-through)

  Event sequence for a typical streaming response:
    message_start
    content_block_start {index: 0, content_block: {type: "text", text: ""}}
    content_block_delta {index: 0, delta: {type: "text_delta", text: "Hello"}}
    content_block_delta {index: 0, delta: {type: "text_delta", text: " world"}}
    content_block_stop {index: 0}
    message_delta {delta: {stop_reason: "end_turn"}, usage: {...}}
    message_stop

  Ported from: src/services/api/claude.ts (streaming section)
  """

  require Logger

  alias ClaudeCode.Types

  # ── Public types ───────────────────────────────────────────────────────

  @type sse_event :: %{
          type: String.t(),
          data: map()
        }

  @type stream_state :: %__MODULE__{
          # Message-level fields (set on message_start)
          message_id: String.t() | nil,
          model: String.t() | nil,
          role: String.t() | nil,
          # Content block accumulation: index → in-progress block
          content_blocks: %{non_neg_integer() => map()},
          # Completed blocks in order
          completed_blocks: [Types.content_block()],
          # Usage counters accumulated across message_start / message_delta
          usage: Types.usage(),
          # Stop reason from message_delta
          stop_reason: String.t() | nil,
          # Time-to-first-token (ms) measured by caller
          ttft_ms: non_neg_integer() | nil
        }

  defstruct message_id: nil,
            model: nil,
            role: nil,
            content_blocks: %{},
            completed_blocks: [],
            usage: %{
              input_tokens: 0,
              output_tokens: 0,
              cache_creation_input_tokens: 0,
              cache_read_input_tokens: 0
            },
            stop_reason: nil,
            ttft_ms: nil

  # ── SSE line parsing ───────────────────────────────────────────────────

  @doc """
  Parse a raw SSE chunk (may contain multiple events) into a list of
  `{event_type, data_map}` tuples. Lines without an event: prefix are
  silently skipped (keepalive comments, empty lines).
  """
  @spec parse_chunk(binary()) :: [{String.t(), map()}]
  def parse_chunk(chunk) when is_binary(chunk) do
    chunk
    |> String.split("\n")
    |> parse_lines(%{}, [])
  end

  # ── State machine ──────────────────────────────────────────────────────

  @doc """
  Initialize a fresh stream state.
  """
  @spec new() :: stream_state()
  def new, do: %__MODULE__{}

  @doc """
  Apply a single parsed SSE event to the stream state. Returns
  `{:ok, updated_state, maybe_completed_block}` where `maybe_completed_block`
  is non-nil only on `content_block_stop`.

  Returns `{:error, reason}` on unrecoverable parsing errors.
  """
  @spec apply_event(stream_state(), String.t(), map()) ::
          {:ok, stream_state(), Types.content_block() | nil}
          | {:error, term()}
  def apply_event(state, "message_start", %{"message" => msg}) do
    usage = merge_usage(state.usage, Map.get(msg, "usage", %{}))

    updated = %{
      state
      | message_id: msg["id"],
        model: msg["model"],
        role: msg["role"],
        usage: usage
    }

    {:ok, updated, nil}
  end

  def apply_event(state, "content_block_start", %{
        "index" => index,
        "content_block" => block
      }) do
    initialized = init_content_block(block)
    updated = put_in(state.content_blocks[index], initialized)
    {:ok, updated, nil}
  end

  def apply_event(state, "content_block_delta", %{"index" => index, "delta" => delta}) do
    case Map.get(state.content_blocks, index) do
      nil ->
        Logger.warning("[Streaming] content_block_delta: no block at index #{index}")
        {:error, {:missing_block, index}}

      block ->
        case apply_delta(block, delta) do
          {:ok, updated_block} ->
            updated_state = put_in(state.content_blocks[index], updated_block)
            {:ok, updated_state, nil}

          {:error, _} = err ->
            err
        end
    end
  end

  def apply_event(state, "content_block_stop", %{"index" => index}) do
    case Map.get(state.content_blocks, index) do
      nil ->
        Logger.warning("[Streaming] content_block_stop: no block at index #{index}")
        {:error, {:missing_block, index}}

      block ->
        case finalize_block(block) do
          {:ok, finished} ->
            # Remove from in-progress, append to completed
            updated = %{
              state
              | content_blocks: Map.delete(state.content_blocks, index),
                completed_blocks: state.completed_blocks ++ [finished]
            }

            {:ok, updated, finished}

          {:error, _} = err ->
            err
        end
    end
  end

  def apply_event(state, "message_delta", %{"delta" => delta} = event) do
    usage = merge_usage(state.usage, Map.get(event, "usage", %{}))
    stop_reason = Map.get(delta, "stop_reason")

    updated = %{state | usage: usage, stop_reason: stop_reason}
    {:ok, updated, nil}
  end

  def apply_event(state, "message_stop", _data) do
    {:ok, state, nil}
  end

  # Unknown event types — silently pass through (forward-compatible)
  def apply_event(state, _type, _data), do: {:ok, state, nil}

  @doc """
  Returns a completed `api_response` map from the final stream state.
  Requires message_start and at least message_delta to have been processed.
  """
  @spec finalize(stream_state()) :: {:ok, Types.api_response()} | {:error, :incomplete}
  def finalize(%__MODULE__{message_id: nil}), do: {:error, :incomplete}

  def finalize(%__MODULE__{} = state) do
    response = %{
      id: state.message_id,
      type: :message,
      role: :assistant,
      content: state.completed_blocks,
      model: state.model,
      stop_reason: parse_stop_reason(state.stop_reason),
      usage: state.usage
    }

    {:ok, response}
  end

  # ── SSE line accumulation ──────────────────────────────────────────────

  # Dispatch complete SSE events (empty line terminates each event block)
  defp parse_lines([], current, acc) do
    acc
    |> Enum.reverse()
    |> maybe_emit(current)
  end

  defp parse_lines(["" | rest], current, acc) do
    new_acc = maybe_emit(acc, current)
    parse_lines(rest, %{}, new_acc)
  end

  defp parse_lines(["event: " <> event | rest], current, acc) do
    parse_lines(rest, Map.put(current, :event, String.trim(event)), acc)
  end

  defp parse_lines(["data: " <> data | rest], current, acc) do
    parse_lines(rest, Map.put(current, :data, String.trim(data)), acc)
  end

  # Skip comments and unknown fields
  defp parse_lines([_ | rest], current, acc) do
    parse_lines(rest, current, acc)
  end

  defp maybe_emit(acc, %{event: event, data: data}) when data != "[DONE]" do
    case Jason.decode(data) do
      {:ok, decoded} ->
        [{event, decoded} | acc]

      {:error, _} ->
        Logger.debug("[Streaming] Failed to decode SSE data: #{inspect(data)}")
        acc
    end
  end

  defp maybe_emit(acc, _), do: acc

  # ── Block initialization ───────────────────────────────────────────────

  # Initialize a content block from content_block_start.
  # Text and thinking delta values are always accumulated from deltas,
  # not from the start event (per API spec the start event may contain
  # the full text but we ignore it to avoid duplication).
  defp init_content_block(%{"type" => "text"} = block) do
    %{"type" => "text", "text" => ""}
    |> Map.merge(Map.drop(block, ["text"]))
  end

  defp init_content_block(%{"type" => "thinking"} = block) do
    %{"type" => "thinking", "thinking" => "", "signature" => ""}
    |> Map.merge(Map.drop(block, ["thinking", "signature"]))
  end

  defp init_content_block(%{"type" => "tool_use"} = block) do
    # input accumulates as raw JSON string; decoded on finalize
    %{"type" => "tool_use", "input" => ""}
    |> Map.merge(Map.drop(block, ["input"]))
  end

  defp init_content_block(block), do: block

  # ── Delta application ──────────────────────────────────────────────────

  defp apply_delta(%{"type" => "text"} = block, %{"type" => "text_delta", "text" => text}) do
    {:ok, Map.update!(block, "text", &(&1 <> text))}
  end

  defp apply_delta(%{"type" => "thinking"} = block, %{
         "type" => "thinking_delta",
         "thinking" => chunk
       }) do
    {:ok, Map.update!(block, "thinking", &(&1 <> chunk))}
  end

  defp apply_delta(%{"type" => "thinking"} = block, %{
         "type" => "signature_delta",
         "signature" => sig
       }) do
    {:ok, Map.put(block, "signature", sig)}
  end

  defp apply_delta(
         %{"type" => type} = block,
         %{"type" => "input_json_delta", "partial_json" => chunk}
       )
       when type in ["tool_use"] do
    {:ok, Map.update!(block, "input", &(&1 <> chunk))}
  end

  # Silently ignore deltas that don't match the expected type combination —
  # forward-compatible with new delta types the API may introduce.
  defp apply_delta(block, _delta), do: {:ok, block}

  # ── Block finalization ─────────────────────────────────────────────────

  defp finalize_block(%{"type" => "text"} = block) do
    {:ok,
     %{
       type: :text,
       text: block["text"] || ""
     }}
  end

  defp finalize_block(%{"type" => "thinking"} = block) do
    {:ok,
     %{
       type: :thinking,
       thinking: block["thinking"] || "",
       signature: block["signature"] || ""
     }}
  end

  defp finalize_block(%{"type" => "redacted_thinking"} = block) do
    {:ok,
     %{
       type: :redacted_thinking,
       data: block["data"] || ""
     }}
  end

  defp finalize_block(%{"type" => "tool_use"} = block) do
    raw_input = block["input"] || "{}"

    case Jason.decode(raw_input) do
      {:ok, input_map} ->
        {:ok,
         %{
           type: :tool_use,
           id: block["id"],
           name: block["name"],
           input: input_map
         }}

      {:error, reason} ->
        Logger.error("[Streaming] Failed to decode tool_use input JSON: #{inspect(reason)}")
        {:error, {:invalid_tool_input_json, reason}}
    end
  end

  # Pass through any block types we don't explicitly handle.
  # Keys remain as strings to avoid exhausting the atom table on untrusted API data.
  defp finalize_block(block) do
    type = Map.get(block, "type", "unknown")
    {:ok, Map.put(block, "type", type)}
  end

  # ── Usage merging ──────────────────────────────────────────────────────

  defp merge_usage(current, incoming) when is_map(incoming) do
    %{
      input_tokens:
        max(current.input_tokens, Map.get(incoming, "input_tokens", 0)),
      output_tokens:
        current.output_tokens + Map.get(incoming, "output_tokens", 0),
      cache_creation_input_tokens:
        max(
          current.cache_creation_input_tokens,
          Map.get(incoming, "cache_creation_input_tokens", 0)
        ),
      cache_read_input_tokens:
        max(
          current.cache_read_input_tokens,
          Map.get(incoming, "cache_read_input_tokens", 0)
        )
    }
  end

  defp merge_usage(current, _), do: current

  # ── Stop reason normalization ──────────────────────────────────────────

  defp parse_stop_reason("end_turn"), do: :end_turn
  defp parse_stop_reason("tool_use"), do: :tool_use
  defp parse_stop_reason("max_tokens"), do: :max_tokens
  defp parse_stop_reason("stop_sequence"), do: :stop_sequence
  defp parse_stop_reason("model_context_window_exceeded"), do: :max_tokens
  defp parse_stop_reason(nil), do: nil

  defp parse_stop_reason(other) when is_binary(other) do
    try do
      String.to_existing_atom(other)
    rescue
      ArgumentError -> other
    end
  end
end
