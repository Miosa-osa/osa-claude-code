defmodule ClaudeCode.Query.Query do
  @moduledoc """
  Core agentic query loop as a GenServer.

  This is the heart of the system: it sends messages to the API, receives
  streaming responses, executes tool calls when requested, collects results,
  and loops back until the model signals end_turn or an abort/error occurs.

  Ported from: src/query.ts

  ## Loop lifecycle

  1. Caller calls `process_message/2` which casts to the GenServer.
  2. GenServer enters `handle_cast(:process, state)`.
  3. Each iteration of the loop:
     a. Applies context management (compaction, token budget).
     b. Calls the API via `ClaudeCode.Services.API` with streaming.
     c. Forwards each chunk to the caller via `send(caller, {:stream_event, ...})`.
     d. Collects `tool_use` blocks.
  4. On `end_turn` with no tool_use blocks → sends `{:done, result}` to caller.
  5. On tool_use blocks → dispatches to `ClaudeCode.Query.ToolRunner`,
     collects results, appends them to message history, and loops via
     `handle_continue(:execute_tools, state)`.
  6. On `max_tokens` → injects recovery message and loops (up to 3 times).
  7. On abort signal → yields interruption message and stops.

  ## Caller contract

  The calling process receives messages in this shape:

      {:stream_start}
      {:stream_event, event}          # raw API SSE events
      {:stream_message, message}      # complete assistant / user messages
      {:stream_tool_start, tool_use}  # tool execution beginning
      {:stream_tool_result, result}   # tool execution finished
      {:done, terminal_reason}
      {:error, reason}
  """

  use GenServer

  require Logger

  alias ClaudeCode.Query.ContextBuilder
  alias ClaudeCode.Query.ToolRunner
  alias ClaudeCode.Services.API

  # Maximum number of times to retry after hitting max_tokens before surfacing
  # the error.  Mirrors MAX_OUTPUT_TOKENS_RECOVERY_LIMIT in query.ts.
  @max_tokens_recovery_limit 3

  # Maximum number of structured output retries before giving up.
  # Mirrors MAX_STRUCTURED_OUTPUT_RETRIES env in QueryEngine.ts.
  # Can be overridden via MAX_STRUCTURED_OUTPUT_RETRIES env var.
  @default_max_structured_output_retries 5

  # The tool name used for structured output enforcement.
  @synthetic_output_tool_name "SyntheticOutput"

  # ── Public API ─────────────────────────────────────────────────────────────

  @type tool_definition :: %{
          name: String.t(),
          description: String.t(),
          input_schema: map()
        }

  @type tool_result :: %{
          type: :tool_result,
          tool_use_id: String.t(),
          content: String.t() | list(map()),
          is_error: boolean()
        }

  @type query_params :: %{
          messages: list(map()),
          system_prompt: String.t() | list(map()),
          tools: list(tool_definition()),
          model: String.t(),
          max_tokens: pos_integer(),
          max_turns: non_neg_integer() | nil,
          auth: ClaudeCode.Services.API.Auth.t(),
          caller: pid(),
          abort_ref: reference() | nil,
          query_source: String.t(),
          # Optional: override max output tokens for this call only.
          max_output_tokens_override: pos_integer() | nil,
          # Optional: if set, compact context when approaching this limit.
          context_window_limit: pos_integer() | nil
        }

  @type stop_reason ::
          :completed
          | :max_turns
          | :aborted_streaming
          | :aborted_tools
          | :hook_stopped
          | :blocking_limit
          | :model_error
          | :prompt_too_long

  # Loop state carried across iterations.  We keep this as a plain map (not a
  # struct) so we can pattern-match the keys we care about in each clause.
  @type loop_state :: %{
          params: query_params(),
          messages: list(map()),
          turn_count: non_neg_integer(),
          max_tokens_recovery_count: non_neg_integer(),
          max_output_tokens_override: pos_integer() | nil,
          # Tool-use blocks collected from the current streaming response.
          pending_tool_use_blocks: list(map()),
          # Tool results waiting to be sent back to the API.
          pending_tool_results: list(map()),
          # Assistant messages from the current streaming response.
          assistant_messages: list(map())
        }

  @doc """
  Start a new query GenServer.  `params` must conform to `query_params()`.
  """
  @spec start_link(query_params()) :: GenServer.on_start()
  def start_link(params) do
    GenServer.start_link(__MODULE__, params)
  end

  @doc """
  Begin processing the conversation.  Returns immediately; the caller
  receives `{:stream_event, ...}` / `{:done, reason}` messages asynchronously.
  """
  @spec process_message(pid(), query_params()) :: :ok
  def process_message(server, params) do
    GenServer.cast(server, {:process, params})
  end

  @doc """
  Signal the running query to abort.  The GenServer will clean up and send
  `{:done, :aborted_streaming}` (or `:aborted_tools`) to the caller.
  """
  @spec abort(pid()) :: :ok
  def abort(server) do
    GenServer.cast(server, :abort)
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl GenServer
  def init(params) do
    state = %{
      params: params,
      messages: params.messages,
      turn_count: 1,
      max_tokens_recovery_count: 0,
      max_output_tokens_override: params[:max_output_tokens_override],
      pending_tool_use_blocks: [],
      pending_tool_results: [],
      assistant_messages: [],
      aborted: false
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_cast({:process, params}, _old_state) do
    # Replace state entirely with the new params so callers can re-use a
    # single GenServer across turns.
    state = %{
      params: params,
      messages: params.messages,
      turn_count: 1,
      max_tokens_recovery_count: 0,
      max_output_tokens_override: params[:max_output_tokens_override],
      pending_tool_use_blocks: [],
      pending_tool_results: [],
      assistant_messages: [],
      aborted: false
    }

    {:noreply, state, {:continue, :run_loop_iteration}}
  end

  def handle_cast(:abort, state) do
    {:noreply, %{state | aborted: true}}
  end

  # ── Main loop iteration ────────────────────────────────────────────────────
  #
  # handle_continue(:run_loop_iteration, …) → calls API, streams response.
  # handle_continue(:execute_tools, …)      → runs tools, then loops back.

  @impl GenServer
  def handle_continue(:run_loop_iteration, state) do
    if state.aborted do
      notify_caller(state, {:done, :aborted_streaming})
      {:noreply, state}
    else
      run_loop_iteration(state)
    end
  end

  def handle_continue(:execute_tools, state) do
    if state.aborted do
      # Emit synthetic tool_result blocks for any tool_use blocks that were
      # started but never finished (mirrors yieldMissingToolResultBlocks).
      interruption_results = build_interruption_results(state.pending_tool_use_blocks)

      notify_caller(state, {:stream_message, build_user_message(interruption_results)})
      notify_caller(state, {:done, :aborted_tools})
      {:noreply, state}
    else
      execute_tools_and_continue(state)
    end
  end

  # ── Private: loop iteration ────────────────────────────────────────────────

  defp run_loop_iteration(state) do
    %{params: params, messages: messages, turn_count: turn_count} = state

    # Check max turns before calling the API.
    if params[:max_turns] && turn_count > params[:max_turns] do
      notify_caller(state, {:stream_message, build_max_turns_message(params.max_turns, turn_count)})
      notify_caller(state, {:done, {:max_turns, turn_count}})
      return_noreply(state)
    else
      # Build the full API payload (system prompt, messages, tools).
      api_request = ContextBuilder.build_request(params, messages)

      notify_caller(state, {:stream_start})

      # Reset per-iteration accumulators.
      state =
        state
        |> Map.put(:pending_tool_use_blocks, [])
        |> Map.put(:pending_tool_results, [])
        |> Map.put(:assistant_messages, [])

      case stream_from_api(api_request, state) do
        {:ok, final_state} ->
          decide_next_step(final_state)

        {:error, reason} ->
          Logger.error("API call failed in query loop: #{inspect(reason)}")
          notify_caller(state, {:error, reason})
          {:noreply, state}
      end
    end
  end

  # ── Private: API streaming ─────────────────────────────────────────────────

  # Calls the API with streaming enabled.  Each chunk is forwarded to the
  # caller and accumulated into the loop state.
  defp stream_from_api(request, state) do
    auth = state.params.auth
    max_output_tokens = state.max_output_tokens_override || request.max_tokens

    call_params = %{
      model: request.model,
      max_tokens: max_output_tokens,
      messages: request.messages,
      system: request.system,
      tools: request.tools,
      stream: true
    }

    case API.stream(call_params, auth) do
      {:ok, stream} ->
        consume_stream(stream, state)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Consume the SSE stream, forwarding events to the caller and accumulating
  # assistant messages + tool_use blocks.
  defp consume_stream(stream, state) do
    Enum.reduce_while(stream, {:ok, state}, fn event, {:ok, acc_state} ->
      if acc_state.aborted do
        {:halt, {:ok, acc_state}}
      else
        new_state = handle_stream_event(event, acc_state)
        {:cont, {:ok, new_state}}
      end
    end)
  end

  defp handle_stream_event(%{type: "message_start"} = event, state) do
    notify_caller(state, {:stream_event, event})
    state
  end

  defp handle_stream_event(%{type: "content_block_start"} = event, state) do
    notify_caller(state, {:stream_event, event})
    state
  end

  defp handle_stream_event(%{type: "content_block_delta"} = event, state) do
    notify_caller(state, {:stream_event, event})
    state
  end

  defp handle_stream_event(%{type: "content_block_stop"} = event, state) do
    notify_caller(state, {:stream_event, event})
    state
  end

  defp handle_stream_event(%{type: "message_delta"} = event, state) do
    notify_caller(state, {:stream_event, event})
    state
  end

  defp handle_stream_event(%{type: "message_stop", message: message} = event, state) do
    notify_caller(state, {:stream_event, event})

    # Extract tool_use blocks and accumulate assistant message.
    tool_use_blocks = extract_tool_use_blocks(message)
    assistant_msg = build_assistant_message(message)

    notify_caller(state, {:stream_message, assistant_msg})

    # For each tool_use block, notify the caller that a tool invocation is
    # starting so the UI can render it immediately.
    Enum.each(tool_use_blocks, fn block ->
      notify_caller(state, {:stream_tool_start, block})
    end)

    state
    |> Map.update(:assistant_messages, [assistant_msg], &[assistant_msg | &1])
    |> Map.update(:pending_tool_use_blocks, tool_use_blocks, &(tool_use_blocks ++ &1))
    |> Map.put(:last_stop_reason, message[:stop_reason])
  end

  defp handle_stream_event(event, state) do
    # Forward unknown events transparently.
    notify_caller(state, {:stream_event, event})
    state
  end

  # ── Private: post-stream decision ─────────────────────────────────────────

  # After streaming completes, decide what to do next.
  defp decide_next_step(state) do
    tool_use_blocks = state.pending_tool_use_blocks
    stop_reason = state.last_stop_reason

    cond do
      # Abort occurred during streaming.
      state.aborted ->
        interruption_results = build_interruption_results(tool_use_blocks)
        notify_caller(state, {:stream_message, build_user_message(interruption_results)})
        notify_caller(state, {:done, :aborted_streaming})
        {:noreply, state}

      # max_tokens hit — try to recover by injecting a continuation message.
      stop_reason == "max_tokens" ->
        handle_max_tokens(state)

      # Tools to execute — continue to the tool execution phase.
      tool_use_blocks != [] ->
        {:noreply, state, {:continue, :execute_tools}}

      # end_turn with no tool calls — we're done.
      true ->
        notify_caller(state, {:done, :completed})
        {:noreply, state}
    end
  end

  # ── Private: max_tokens recovery ──────────────────────────────────────────

  # Mirrors the multi-turn max_tokens recovery in query.ts (lines 1223–1252).
  # Injects a "resume directly" meta-message and loops up to 3 times.
  defp handle_max_tokens(state) do
    count = state.max_tokens_recovery_count

    if count < @max_tokens_recovery_limit do
      recovery_message = %{
        role: "user",
        content:
          "Output token limit hit. Resume directly — no apology, no recap of what you were doing. " <>
            "Pick up mid-thought if that is where the cut happened. Break remaining work into smaller pieces."
      }

      # Append assistant messages from this turn + recovery message.
      new_messages =
        state.messages ++
          Enum.reverse(state.assistant_messages) ++
          [recovery_message]

      new_state = %{
        state
        | messages: new_messages,
          turn_count: state.turn_count + 1,
          max_tokens_recovery_count: count + 1,
          max_output_tokens_override: nil
      }

      {:noreply, new_state, {:continue, :run_loop_iteration}}
    else
      # Recovery exhausted — surface the error.
      last_assistant = List.first(state.assistant_messages)

      if last_assistant do
        notify_caller(state, {:stream_message, last_assistant})
      end

      notify_caller(state, {:done, :max_tokens_exhausted})
      {:noreply, state}
    end
  end

  # ── Private: tool execution ────────────────────────────────────────────────

  # Execute all pending tool_use blocks, collect results, then continue the
  # loop.  Uses handle_continue so the process stays responsive to abort
  # signals between tool executions.
  defp execute_tools_and_continue(state) do
    tool_use_blocks = state.pending_tool_use_blocks

    tool_results =
      tool_use_blocks
      |> Enum.map(&execute_single_tool(&1, state))
      |> Enum.map(fn {block, result} ->
        tool_result = %{
          type: "tool_result",
          tool_use_id: block["id"],
          content: result.content,
          is_error: result[:is_error] || false
        }

        notify_caller(state, {:stream_tool_result, tool_result})
        tool_result
      end)

    # Append all assistant messages from this turn + tool results to history.
    new_messages =
      state.messages ++
        Enum.reverse(state.assistant_messages) ++
        [build_user_message(tool_results)]

    next_turn_count = state.turn_count + 1

    # Check structured output retry limit (CC-db8 fix).
    # When a JSON schema is enforced, the model must call SyntheticOutput.
    # If it keeps failing, cap the retries to avoid infinite loops.
    if structured_output_retries_exceeded?(new_messages) do
      max = max_structured_output_retries()

      notify_caller(state, {:done, {:max_structured_output_retries, max}})
      {:noreply, state}
    else
    # Check max turns before looping.
    if state.params[:max_turns] && next_turn_count > state.params.max_turns do
      notify_caller(
        state,
        {:stream_message, build_max_turns_message(state.params.max_turns, next_turn_count)}
      )

      notify_caller(state, {:done, {:max_turns, next_turn_count}})
      {:noreply, state}
    else
      new_state = %{
        state
        | messages: new_messages,
          turn_count: next_turn_count,
          max_tokens_recovery_count: 0,
          max_output_tokens_override: nil
      }

      {:noreply, new_state, {:continue, :run_loop_iteration}}
    end
    end
  end

  # Execute a single tool and return {tool_use_block, result}.
  defp execute_single_tool(block, state) do
    result = ToolRunner.run(block, state.params)
    {block, result}
  end

  # ── Private: message construction ─────────────────────────────────────────

  defp extract_tool_use_blocks(%{content: content}) when is_list(content) do
    Enum.filter(content, &(&1["type"] == "tool_use" or &1[:type] == :tool_use))
  end

  defp extract_tool_use_blocks(_), do: []

  defp build_assistant_message(raw_message) do
    %{
      role: "assistant",
      content: raw_message[:content] || raw_message["content"] || [],
      stop_reason: raw_message[:stop_reason] || raw_message["stop_reason"],
      usage: raw_message[:usage] || raw_message["usage"]
    }
  end

  # Build a user message that wraps tool_result blocks.
  defp build_user_message(tool_results) when is_list(tool_results) do
    %{role: "user", content: tool_results}
  end

  # Build synthetic tool_result error blocks for tool_use blocks that were
  # never executed (e.g. because of an abort).
  # Mirrors yieldMissingToolResultBlocks in query.ts.
  defp build_interruption_results(tool_use_blocks) do
    Enum.map(tool_use_blocks, fn block ->
      %{
        type: "tool_result",
        tool_use_id: block["id"] || block[:id],
        content: "Interrupted by user",
        is_error: true
      }
    end)
  end

  defp build_max_turns_message(max_turns, turn_count) do
    %{
      type: :attachment,
      attachment: %{
        type: :max_turns_reached,
        max_turns: max_turns,
        turn_count: turn_count
      }
    }
  end

  # ── Private: structured output retry cap ──────────────────────────────────

  defp max_structured_output_retries do
    case System.get_env("MAX_STRUCTURED_OUTPUT_RETRIES") do
      nil -> @default_max_structured_output_retries
      val ->
        case Integer.parse(val) do
          {n, _} when n > 0 -> n
          _ -> @default_max_structured_output_retries
        end
    end
  end

  defp structured_output_retries_exceeded?(messages) do
    count = count_tool_calls(messages, @synthetic_output_tool_name)
    count >= max_structured_output_retries()
  end

  defp count_tool_calls(messages, tool_name) do
    Enum.count(messages, fn msg ->
      content = msg[:content] || msg["content"]

      cond do
        is_list(content) ->
          Enum.any?(content, fn block ->
            block_type = block[:type] || block["type"]
            block_name = block[:name] || block["name"]
            block_type in [:tool_use, "tool_use"] and block_name == tool_name
          end)

        true ->
          false
      end
    end)
  end

  # ── Private: caller notification ──────────────────────────────────────────

  defp notify_caller(state, message) do
    send(state.params.caller, message)
  end

  # Convenience to avoid having to write {:noreply, state} everywhere.
  defp return_noreply(state), do: {:noreply, state}
end
