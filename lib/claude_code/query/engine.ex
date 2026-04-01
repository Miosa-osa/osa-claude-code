defmodule ClaudeCode.Query.Engine do
  @moduledoc """
  Non-interactive query engine.

  Owns the query lifecycle for a single conversation — equivalent to the
  `QueryEngine` class in `src/QueryEngine.ts`.  One Engine per conversation.
  Each `submit_message/3` call starts a new turn within the same conversation;
  state (message history, token usage, permission denials) persists across
  turns.

  ## Usage

      {:ok, engine} = Engine.new(config)

      for message <- Engine.submit_message(engine, "What is 2+2?") do
        IO.inspect(message)
      end

  ## Design

  `Engine` is a plain process-less struct.  The actual streaming is handled
  by `ClaudeCode.Query.Query` (a GenServer).  `submit_message/3` starts a
  transient Query GenServer, subscribes to its messages, collects them into
  an `Enumerable`, and returns when the GenServer sends `{:done, reason}`.

  This keeps the Engine itself free of OTP boilerplate while still giving
  callers a clean lazy-stream interface identical to the TS `AsyncGenerator`.
  """

  require Logger

  alias ClaudeCode.Query.ContextBuilder
  alias ClaudeCode.Query.Query
  alias ClaudeCode.Services.API.Auth

  # ── Types ──────────────────────────────────────────────────────────────────

  @type sdk_message ::
          {:assistant, map()}
          | {:user, map()}
          | {:stream_event, map()}
          | {:tool_start, map()}
          | {:tool_result, map()}
          | {:result, result_message()}

  @type result_subtype ::
          :success
          | :error_max_turns
          | :error_max_budget_usd
          | :error_max_structured_output_retries
          | :error_during_execution

  @type result_message :: %{
          subtype: result_subtype(),
          is_error: boolean(),
          duration_ms: non_neg_integer(),
          num_turns: non_neg_integer(),
          result: String.t(),
          stop_reason: String.t() | nil,
          total_cost_usd: float(),
          usage: map(),
          errors: list(String.t())
        }

  @type config :: %{
          required(:auth) => Auth.t(),
          required(:model) => String.t(),
          required(:tools) => list(map()),
          optional(:custom_system_prompt) => String.t() | nil,
          optional(:append_system_prompt) => String.t() | nil,
          optional(:initial_messages) => list(map()),
          optional(:max_turns) => pos_integer() | nil,
          optional(:max_budget_usd) => float() | nil,
          optional(:verbose) => boolean(),
          optional(:working_directory) => String.t()
        }

  @type t :: %__MODULE__{
          config: config(),
          messages: list(map()),
          total_usage: map(),
          permission_denials: list(map()),
          turn_count: non_neg_integer()
        }

  defstruct [
    :config,
    messages: [],
    total_usage: %{
      input_tokens: 0,
      output_tokens: 0,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 0
    },
    permission_denials: [],
    turn_count: 0
  ]

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Create a new engine from `config`.

  Config keys:
  - `:auth`                   — `ClaudeCode.Services.API.Auth.t()` (required)
  - `:model`                  — model string, e.g. `"claude-opus-4-5"` (required)
  - `:tools`                  — list of tool definitions (required)
  - `:custom_system_prompt`   — replaces the default system prompt
  - `:append_system_prompt`   — appended after the default system prompt
  - `:initial_messages`       — seed the conversation with prior messages
  - `:max_turns`              — hard limit on agentic loop iterations
  - `:max_budget_usd`         — stop when cumulative cost exceeds this USD amount
  - `:working_directory`      — cwd for tools that need filesystem access
  - `:verbose`                — log extra debug info
  """
  @spec new(config()) :: {:ok, t()} | {:error, term()}
  def new(config) do
    unless Map.has_key?(config, :auth), do: raise(ArgumentError, ":auth is required")
    unless Map.has_key?(config, :model), do: raise(ArgumentError, ":model is required")
    unless Map.has_key?(config, :tools), do: raise(ArgumentError, ":tools is required")

    engine = %__MODULE__{
      config: config,
      messages: config[:initial_messages] || []
    }

    {:ok, engine}
  end

  @doc """
  Submit a new user message and return a lazy stream of `sdk_message()` values.

  The stream is synchronous: iterating it drives the query loop and blocks
  until the model sends `end_turn` (or the loop hits max_turns / budget).

  The final element of the stream is always `{:result, result_message()}`.

  `options` may include:
  - `:uuid`   — override the UUID attached to the user message
  - `:is_meta` — mark this message as a meta/system-injected turn
  """
  @spec submit_message(t(), String.t() | list(map()), keyword()) ::
          Enumerable.t(sdk_message())
  def submit_message(%__MODULE__{} = engine, prompt, opts \\ []) do
    Stream.resource(
      fn -> start_query(engine, prompt, opts) end,
      &collect_next/1,
      &cleanup/1
    )
  end

  @doc """
  Interrupt a running query.  Pass the `query_pid` returned in the stream
  accumulator (not directly accessible from the stream API — use
  `abort_ref` if you need manual cancellation).
  """
  @spec interrupt(pid()) :: :ok
  def interrupt(query_pid) when is_pid(query_pid) do
    Query.abort(query_pid)
  end

  # ── Private: stream resource callbacks ────────────────────────────────────

  # Called once to set up the stream.  Starts a transient Query GenServer and
  # returns the initial accumulator for the Stream.resource.
  defp start_query(engine, prompt, opts) do
    start_time = System.monotonic_time(:millisecond)

    system_prompt = ContextBuilder.build_system_prompt(engine.config)
    user_message = build_user_message(prompt, opts)
    messages = engine.messages ++ [user_message]

    query_params = %{
      messages: messages,
      system_prompt: system_prompt,
      tools: engine.config.tools,
      model: engine.config.model,
      max_tokens: default_max_tokens(),
      max_turns: engine.config[:max_turns],
      auth: engine.config.auth,
      caller: self(),
      abort_ref: nil,
      query_source: "sdk"
    }

    {:ok, query_pid} = Query.start_link(query_params)
    Query.process_message(query_pid, query_params)

    %{
      query_pid: query_pid,
      engine: engine,
      start_time: start_time,
      done: false,
      buffered: [],
      turn_count: 0,
      last_stop_reason: nil,
      total_usage: engine.total_usage
    }
  end

  # Called repeatedly to pull the next element(s) from the stream.
  # Returns `{[element], new_acc}` or `{:halt, acc}`.
  defp collect_next(%{done: true} = acc) do
    {:halt, acc}
  end

  defp collect_next(%{buffered: [msg | rest]} = acc) do
    {[msg], %{acc | buffered: rest}}
  end

  defp collect_next(acc) do
    receive do
      {:stream_start} ->
        {[], acc}

      {:stream_event, event} ->
        {[{:stream_event, event}], acc}

      {:stream_message, %{role: "assistant"} = msg} ->
        new_acc = %{acc | turn_count: acc.turn_count}
        {[{:assistant, msg}], new_acc}

      {:stream_message, %{role: "user"} = msg} ->
        new_acc = %{acc | turn_count: acc.turn_count + 1}
        {[{:user, msg}], new_acc}

      {:stream_message, msg} ->
        {[{:message, msg}], acc}

      {:stream_tool_start, block} ->
        {[{:tool_start, block}], acc}

      {:stream_tool_result, result} ->
        {[{:tool_result, result}], acc}

      {:done, terminal_reason} ->
        result = build_result_message(terminal_reason, acc)
        {[{:result, result}], %{acc | done: true}}

      {:error, reason} ->
        result = build_error_result(reason, acc)
        {[{:result, result}], %{acc | done: true}}
    after
      # 10-minute timeout — long enough for any reasonable tool call.
      600_000 ->
        result = build_error_result(:timeout, acc)
        {[{:result, result}], %{acc | done: true}}
    end
  end

  # Called when the stream is halted (normally or by exception).
  defp cleanup(%{query_pid: pid}) when is_pid(pid) do
    if Process.alive?(pid) do
      Query.abort(pid)
      # Give the GenServer a moment to clean up, then hard-stop.
      Process.sleep(100)

      if Process.alive?(pid) do
        Process.exit(pid, :kill)
      end
    end
  end

  defp cleanup(_acc), do: :ok

  # ── Private: message construction ─────────────────────────────────────────

  defp build_user_message(prompt, opts) when is_binary(prompt) do
    %{
      role: "user",
      content: prompt,
      uuid: opts[:uuid] || generate_uuid(),
      is_meta: opts[:is_meta] || false,
      timestamp: DateTime.utc_now()
    }
  end

  defp build_user_message(blocks, opts) when is_list(blocks) do
    %{
      role: "user",
      content: blocks,
      uuid: opts[:uuid] || generate_uuid(),
      is_meta: opts[:is_meta] || false,
      timestamp: DateTime.utc_now()
    }
  end

  defp build_result_message(terminal_reason, acc) do
    duration_ms = System.monotonic_time(:millisecond) - acc.start_time

    base = %{
      is_error: false,
      duration_ms: duration_ms,
      num_turns: acc.turn_count,
      result: "",
      stop_reason: acc[:last_stop_reason],
      total_cost_usd: 0.0,
      usage: acc.total_usage,
      errors: []
    }

    case terminal_reason do
      :completed ->
        Map.put(base, :subtype, :success)

      {:max_turns, count} ->
        base
        |> Map.put(:subtype, :error_max_turns)
        |> Map.put(:is_error, true)
        |> Map.put(:num_turns, count)
        |> Map.put(:errors, ["Reached maximum number of turns (#{acc.engine.config[:max_turns]})"])

      {:max_structured_output_retries, max} ->
        base
        |> Map.put(:subtype, :error_max_structured_output_retries)
        |> Map.put(:is_error, true)
        |> Map.put(:errors, ["Failed to provide valid structured output after #{max} attempts"])

      :max_tokens_exhausted ->
        base
        |> Map.put(:subtype, :error_during_execution)
        |> Map.put(:is_error, true)
        |> Map.put(:errors, ["Output token limit hit and recovery exhausted"])

      :aborted_streaming ->
        base
        |> Map.put(:subtype, :success)
        |> Map.put(:stop_reason, "interrupted")

      :aborted_tools ->
        base
        |> Map.put(:subtype, :success)
        |> Map.put(:stop_reason, "interrupted_tools")

      _other ->
        base
        |> Map.put(:subtype, :success)
    end
  end

  defp build_error_result(reason, acc) do
    duration_ms = System.monotonic_time(:millisecond) - acc.start_time

    %{
      subtype: :error_during_execution,
      is_error: true,
      duration_ms: duration_ms,
      num_turns: acc.turn_count,
      result: "",
      stop_reason: nil,
      total_cost_usd: 0.0,
      usage: acc.total_usage,
      errors: [inspect(reason)]
    }
  end

  defp default_max_tokens, do: 8192

  defp generate_uuid do
    # UUID v4: 128 random bits with version (4) and variant (10) fields set.
    <<a0::32, b0::16, _v::4, c0::12, _var::2, d0::62>> = :crypto.strong_rand_bytes(16)

    hex =
      <<a0::32, b0::16, 4::4, c0::12, 0b10::2, d0::62>>
      |> Base.encode16(case: :lower)

    <<p1::binary-size(8), p2::binary-size(4), p3::binary-size(4), p4::binary-size(4), p5::binary-size(12)>> =
      hex

    "#{p1}-#{p2}-#{p3}-#{p4}-#{p5}"
  end
end
