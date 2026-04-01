defmodule ClaudeCode.Utils.Telemetry.SessionTracing do
  @moduledoc """
  Session tracing for ClaudeCode using Elixir's `:telemetry` library.

  Ported from: src/utils/telemetry/sessionTracing.ts

  The TypeScript implementation uses OpenTelemetry spans backed by
  `AsyncLocalStorage` for context propagation.  In Elixir the natural
  equivalent is:

  - Span state is held in `Agent` (a single stateful process per BEAM node)
    rather than thread-local / async-local storage.
  - Context propagation across async boundaries follows Elixir's process
    dictionary or explicit pass-through, depending on the call site.
  - `:telemetry.span/3` is used for well-bounded operations; for long-lived
    "interaction" spans we emit `start` / `stop` events manually.

  Span lifecycle events are emitted as `:telemetry` measurements so that
  external handlers (TelemetryMetrics, Honeycomb, Prometheus, etc.) can
  consume them without coupling to any specific tracing backend.

  ## Span event names

  | Span type          | `:telemetry` event                      |
  |--------------------|-----------------------------------------|
  | interaction        | `[:claude_code, :interaction, :start]`  |
  |                    | `[:claude_code, :interaction, :stop]`   |
  | llm_request        | `[:claude_code, :llm_request, :start]`  |
  |                    | `[:claude_code, :llm_request, :stop]`   |
  | tool               | `[:claude_code, :tool, :start]`         |
  |                    | `[:claude_code, :tool, :stop]`          |
  | hook               | `[:claude_code, :hook, :start]`         |
  |                    | `[:claude_code, :hook, :stop]`          |

  Each `:start` measurement carries `%{system_time: integer()}` and the
  `:stop` / `:stop` measurement carries `%{duration: integer()}` (in native
  time units, convertible via `:erlang.convert_time_unit/3`).
  """

  use Agent

  alias ClaudeCode.Utils.Telemetry.BetaSessionTracing
  alias ClaudeCode.Utils.Telemetry.PerfettoTracing

  # TTL for orphaned spans: 30 minutes in milliseconds
  @span_ttl_ms 30 * 60 * 1000

  # ── State ──────────────────────────────────────────────────────────────

  defmodule SpanContext do
    @moduledoc false
    @enforce_keys [:span_id, :span_type, :start_time]
    defstruct [
      :span_id,
      :span_type,
      :start_time,
      :attributes,
      :perfetto_span_id,
      ended: false
    ]

    @type t :: %__MODULE__{
            span_id: String.t(),
            span_type: atom(),
            start_time: integer(),
            attributes: map(),
            perfetto_span_id: String.t() | nil,
            ended: boolean()
          }
  end

  defmodule State do
    @moduledoc false
    defstruct active_spans: %{},
              interaction_span: nil,
              tool_span: nil,
              interaction_sequence: 0

    @type t :: %__MODULE__{
            active_spans: %{String.t() => SpanContext.t()},
            interaction_span: SpanContext.t() | nil,
            tool_span: SpanContext.t() | nil,
            interaction_sequence: non_neg_integer()
          }
  end

  # ── Agent lifecycle ────────────────────────────────────────────────────

  @doc false
  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %State{} end, name: __MODULE__)
  end

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return `true` when any tracing (enhanced telemetry or beta) is enabled.
  """
  @spec tracing_enabled?() :: boolean()
  def tracing_enabled? do
    enhanced_telemetry_enabled?() or BetaSessionTracing.beta_tracing_enabled?()
  end

  @doc """
  Check whether enhanced telemetry is enabled.

  Priority: `CLAUDE_CODE_ENHANCED_TELEMETRY_BETA` env var > user type.
  """
  @spec enhanced_telemetry_enabled?() :: boolean()
  def enhanced_telemetry_enabled? do
    env = System.get_env("CLAUDE_CODE_ENHANCED_TELEMETRY_BETA") ||
           System.get_env("ENABLE_ENHANCED_TELEMETRY_BETA")

    cond do
      env in ["1", "true", "yes"] -> true
      env in ["0", "false", "no"] -> false
      System.get_env("USER_TYPE") == "ant" -> true
      true -> false
    end
  end

  @doc """
  Start an interaction span wrapping a user request → Claude response cycle.

  Returns a `span_id` string that callers can pass to `end_interaction_span/1`.
  """
  @spec start_interaction_span(String.t()) :: String.t()
  def start_interaction_span(user_prompt) do
    perfetto_span_id =
      if PerfettoTracing.enabled?() do
        PerfettoTracing.start_interaction_span(user_prompt)
      end

    span_id = generate_span_id()
    start_time = System.monotonic_time(:millisecond)

    is_prompt_logging_on = System.get_env("OTEL_LOG_USER_PROMPTS") in ["1", "true", "yes"]
    prompt_to_log = if is_prompt_logging_on, do: user_prompt, else: "<REDACTED>"

    attrs = %{
      "span.type" => "interaction",
      "user_prompt" => prompt_to_log,
      "user_prompt_length" => String.length(user_prompt)
    }

    span_ctx = %SpanContext{
      span_id: span_id,
      span_type: :interaction,
      start_time: start_time,
      attributes: attrs,
      perfetto_span_id: perfetto_span_id
    }

    Agent.update(__MODULE__, fn state ->
      sequence = state.interaction_sequence + 1
      updated_ctx = %{span_ctx | attributes: Map.put(attrs, "interaction.sequence", sequence)}

      %State{
        state
        | active_spans: Map.put(state.active_spans, span_id, updated_ctx),
          interaction_span: updated_ctx,
          interaction_sequence: sequence
      }
    end)

    if tracing_enabled?() do
      BetaSessionTracing.add_beta_interaction_attributes(span_id, user_prompt)
    end

    :telemetry.execute(
      [:claude_code, :interaction, :start],
      %{system_time: System.system_time()},
      %{span_id: span_id, user_prompt_length: String.length(user_prompt)}
    )

    span_id
  end

  @doc """
  End the active interaction span and emit the `:stop` telemetry event.
  """
  @spec end_interaction_span() :: :ok
  def end_interaction_span do
    span_ctx = Agent.get(__MODULE__, & &1.interaction_span)

    case span_ctx do
      nil ->
        :ok

      %SpanContext{ended: true} ->
        :ok

      ctx ->
        if ctx.perfetto_span_id do
          PerfettoTracing.end_interaction_span(ctx.perfetto_span_id)
        end

        duration_ms = System.monotonic_time(:millisecond) - ctx.start_time

        Agent.update(__MODULE__, fn state ->
          %State{
            state
            | active_spans: Map.delete(state.active_spans, ctx.span_id),
              interaction_span: nil
          }
        end)

        :telemetry.execute(
          [:claude_code, :interaction, :stop],
          %{duration: duration_ms},
          %{span_id: ctx.span_id, duration_ms: duration_ms}
        )

        :ok
    end
  end

  @doc """
  Start an LLM request span.

  `metadata` may contain:
  - `:model` — model identifier (required)
  - `:query_source` — agent name / origin label
  - `:fast_mode` — boolean (maps to `speed: "fast" | "normal"`)
  - `:new_context` — `LLMRequestNewContext`-equivalent map
  """
  @spec start_llm_request_span(String.t(), map()) :: String.t()
  def start_llm_request_span(model, metadata \\ %{}) do
    perfetto_span_id =
      if PerfettoTracing.enabled?() do
        PerfettoTracing.start_llm_request_span(%{
          model: model,
          query_source: metadata[:query_source]
        })
      end

    span_id = generate_span_id()
    start_time = System.monotonic_time(:millisecond)

    speed = if metadata[:fast_mode], do: "fast", else: "normal"

    attrs = %{
      "span.type" => "llm_request",
      "model" => model,
      "speed" => speed
    }

    attrs =
      case metadata[:query_source] do
        nil -> attrs
        qs -> Map.put(attrs, "query_source", qs)
      end

    span_ctx = %SpanContext{
      span_id: span_id,
      span_type: :llm_request,
      start_time: start_time,
      attributes: attrs,
      perfetto_span_id: perfetto_span_id
    }

    Agent.update(__MODULE__, fn state ->
      %State{state | active_spans: Map.put(state.active_spans, span_id, span_ctx)}
    end)

    if tracing_enabled?() and metadata[:new_context] do
      BetaSessionTracing.add_beta_llm_request_attributes(
        span_id,
        metadata[:new_context],
        metadata[:messages_for_api]
      )
    end

    :telemetry.execute(
      [:claude_code, :llm_request, :start],
      %{system_time: System.system_time()},
      %{span_id: span_id, model: model}
    )

    span_id
  end

  @doc """
  End an LLM request span identified by `span_id`.

  `metadata` may contain: `:input_tokens`, `:output_tokens`,
  `:cache_read_tokens`, `:cache_creation_tokens`, `:success`, `:status_code`,
  `:error`, `:attempt`, `:ttft_ms`, `:model_output`, `:thinking_output`,
  `:has_tool_call`, `:request_setup_ms`, `:attempt_start_times`.
  """
  @spec end_llm_request_span(String.t(), map()) :: :ok
  def end_llm_request_span(span_id, metadata \\ %{}) do
    span_ctx = Agent.get(__MODULE__, &Map.get(&1.active_spans, span_id))

    case span_ctx do
      nil ->
        :ok

      ctx ->
        duration_ms = System.monotonic_time(:millisecond) - ctx.start_time

        if ctx.perfetto_span_id do
          PerfettoTracing.end_llm_request_span(ctx.perfetto_span_id, %{
            ttft_ms: metadata[:ttft_ms],
            ttlt_ms: duration_ms,
            prompt_tokens: metadata[:input_tokens],
            output_tokens: metadata[:output_tokens],
            cache_read_tokens: metadata[:cache_read_tokens],
            cache_creation_tokens: metadata[:cache_creation_tokens],
            success: metadata[:success],
            error: metadata[:error],
            request_setup_ms: metadata[:request_setup_ms],
            attempt_start_times: metadata[:attempt_start_times]
          })
        end

        end_attrs =
          %{duration_ms: duration_ms}
          |> maybe_put_meta(:input_tokens, metadata)
          |> maybe_put_meta(:output_tokens, metadata)
          |> maybe_put_meta(:cache_read_tokens, metadata)
          |> maybe_put_meta(:cache_creation_tokens, metadata)
          |> maybe_put_meta(:success, metadata)
          |> maybe_put_meta(:status_code, metadata)
          |> maybe_put_meta(:error, metadata)
          |> maybe_put_meta(:attempt, metadata)
          |> maybe_put_meta(:ttft_ms, metadata)
          |> maybe_put_meta(:has_tool_call, metadata)

        Agent.update(__MODULE__, fn state ->
          %State{state | active_spans: Map.delete(state.active_spans, span_id)}
        end)

        :telemetry.execute(
          [:claude_code, :llm_request, :stop],
          %{duration: duration_ms},
          Map.merge(end_attrs, %{span_id: span_id})
        )

        :ok
    end
  end

  @doc """
  Start a tool span.

  `tool_name` is the name of the tool being invoked.
  `attrs` is a map of additional attributes.
  `tool_input` — if provided, beta tracing attributes will be attached.
  """
  @spec start_tool_span(String.t(), map(), String.t() | nil) :: String.t()
  def start_tool_span(tool_name, attrs \\ %{}, tool_input \\ nil) do
    perfetto_span_id =
      if PerfettoTracing.enabled?() do
        PerfettoTracing.start_tool_span(tool_name, attrs)
      end

    span_id = generate_span_id()
    start_time = System.monotonic_time(:millisecond)

    span_attrs =
      Map.merge(%{"span.type" => "tool", "tool_name" => tool_name}, attrs)

    span_ctx = %SpanContext{
      span_id: span_id,
      span_type: :tool,
      start_time: start_time,
      attributes: span_attrs,
      perfetto_span_id: perfetto_span_id
    }

    Agent.update(__MODULE__, fn state ->
      %State{
        state
        | active_spans: Map.put(state.active_spans, span_id, span_ctx),
          tool_span: span_ctx
      }
    end)

    if tracing_enabled?() and tool_input do
      BetaSessionTracing.add_beta_tool_input_attributes(span_id, tool_name, tool_input)
    end

    :telemetry.execute(
      [:claude_code, :tool, :start],
      %{system_time: System.system_time()},
      %{span_id: span_id, tool_name: tool_name}
    )

    span_id
  end

  @doc """
  End a tool span identified by `span_id`.
  """
  @spec end_tool_span(String.t(), String.t() | nil, non_neg_integer() | nil) :: :ok
  def end_tool_span(span_id, tool_result \\ nil, result_tokens \\ nil) do
    span_ctx = Agent.get(__MODULE__, &Map.get(&1.active_spans, span_id))

    case span_ctx do
      nil ->
        :ok

      ctx ->
        duration_ms = System.monotonic_time(:millisecond) - ctx.start_time

        if ctx.perfetto_span_id do
          PerfettoTracing.end_tool_span(ctx.perfetto_span_id, %{
            success: true,
            result_tokens: result_tokens
          })
        end

        end_attrs = %{duration_ms: duration_ms}

        end_attrs =
          if result_tokens, do: Map.put(end_attrs, :result_tokens, result_tokens), else: end_attrs

        end_attrs =
          if tool_result and tracing_enabled?() do
            tool_name = ctx.attributes["tool_name"] || "unknown"
            BetaSessionTracing.add_beta_tool_result_attributes(end_attrs, tool_name, tool_result)
          else
            end_attrs
          end

        Agent.update(__MODULE__, fn state ->
          tool_span =
            if state.tool_span && state.tool_span.span_id == span_id, do: nil, else: state.tool_span

          %State{
            state
            | active_spans: Map.delete(state.active_spans, span_id),
              tool_span: tool_span
          }
        end)

        :telemetry.execute(
          [:claude_code, :tool, :stop],
          %{duration: duration_ms},
          Map.merge(end_attrs, %{span_id: span_id})
        )

        :ok
    end
  end

  @doc """
  Start a hook execution span.
  """
  @spec start_hook_span(String.t(), String.t(), non_neg_integer(), String.t()) :: String.t()
  def start_hook_span(hook_event, hook_name, num_hooks, hook_definitions) do
    unless BetaSessionTracing.beta_tracing_enabled?() do
      generate_span_id()
    else
      span_id = generate_span_id()
      start_time = System.monotonic_time(:millisecond)

      attrs = %{
        "span.type" => "hook",
        "hook_event" => hook_event,
        "hook_name" => hook_name,
        "num_hooks" => num_hooks,
        "hook_definitions" => hook_definitions
      }

      span_ctx = %SpanContext{
        span_id: span_id,
        span_type: :hook,
        start_time: start_time,
        attributes: attrs
      }

      Agent.update(__MODULE__, fn state ->
        %State{state | active_spans: Map.put(state.active_spans, span_id, span_ctx)}
      end)

      :telemetry.execute(
        [:claude_code, :hook, :start],
        %{system_time: System.system_time()},
        %{span_id: span_id, hook_event: hook_event, hook_name: hook_name}
      )

      span_id
    end
  end

  @doc """
  End a hook span.
  """
  @spec end_hook_span(String.t(), map()) :: :ok
  def end_hook_span(span_id, metadata \\ %{}) do
    unless BetaSessionTracing.beta_tracing_enabled?() do
      :ok
    else
      span_ctx = Agent.get(__MODULE__, &Map.get(&1.active_spans, span_id))

      case span_ctx do
        nil ->
          :ok

        ctx ->
          duration_ms = System.monotonic_time(:millisecond) - ctx.start_time

          end_attrs =
            %{duration_ms: duration_ms}
            |> maybe_put_meta(:num_success, metadata)
            |> maybe_put_meta(:num_blocking, metadata)
            |> maybe_put_meta(:num_non_blocking_error, metadata)
            |> maybe_put_meta(:num_cancelled, metadata)

          Agent.update(__MODULE__, fn state ->
            %State{state | active_spans: Map.delete(state.active_spans, span_id)}
          end)

          :telemetry.execute(
            [:claude_code, :hook, :stop],
            %{duration: duration_ms},
            Map.merge(end_attrs, %{span_id: span_id})
          )

          :ok
      end
    end
  end

  @doc """
  Execute `fun` within a named span, emitting start/stop telemetry.

  Returns the value returned by `fun`.  If `fun` raises, the exception is
  re-raised after emitting the stop event with an `:error` measurement.
  """
  @spec execute_in_span(String.t(), (String.t() -> term()), map()) :: term()
  def execute_in_span(span_name, fun, attrs \\ %{}) do
    span_id = generate_span_id()
    start_time = System.monotonic_time(:millisecond)

    full_attrs = Map.merge(%{"span.type" => "tool"}, attrs)

    span_ctx = %SpanContext{
      span_id: span_id,
      span_type: :tool,
      start_time: start_time,
      attributes: full_attrs
    }

    Agent.update(__MODULE__, fn state ->
      %State{state | active_spans: Map.put(state.active_spans, span_id, span_ctx)}
    end)

    :telemetry.execute(
      [:claude_code, :span, :start],
      %{system_time: System.system_time()},
      %{span_id: span_id, span_name: span_name}
    )

    try do
      result = fun.(span_id)
      duration_ms = System.monotonic_time(:millisecond) - start_time

      Agent.update(__MODULE__, fn state ->
        %State{state | active_spans: Map.delete(state.active_spans, span_id)}
      end)

      :telemetry.execute(
        [:claude_code, :span, :stop],
        %{duration: duration_ms},
        %{span_id: span_id, span_name: span_name, success: true}
      )

      result
    rescue
      err ->
        duration_ms = System.monotonic_time(:millisecond) - start_time

        Agent.update(__MODULE__, fn state ->
          %State{state | active_spans: Map.delete(state.active_spans, span_id)}
        end)

        :telemetry.execute(
          [:claude_code, :span, :stop],
          %{duration: duration_ms},
          %{span_id: span_id, span_name: span_name, success: false, error: Exception.message(err)}
        )

        reraise err, __STACKTRACE__
    end
  end

  @doc """
  Return the current active span_id (tool span takes precedence over
  interaction span), or `nil` if none is active.
  """
  @spec current_span_id() :: String.t() | nil
  def current_span_id do
    Agent.get(__MODULE__, fn state ->
      cond do
        state.tool_span -> state.tool_span.span_id
        state.interaction_span -> state.interaction_span.span_id
        true -> nil
      end
    end)
  end

  @doc """
  Remove stale spans older than `@span_ttl_ms` from the active span map.
  Called periodically to prevent memory leaks from unclosed spans.
  """
  @spec evict_stale_spans() :: :ok
  def evict_stale_spans do
    now = System.monotonic_time(:millisecond)
    cutoff = now - @span_ttl_ms

    Agent.update(__MODULE__, fn state ->
      fresh =
        state.active_spans
        |> Enum.reject(fn {_id, ctx} -> ctx.start_time < cutoff end)
        |> Map.new()

      %State{state | active_spans: fresh}
    end)
  end

  # ── Private helpers ────────────────────────────────────────────────────

  @spec generate_span_id() :: String.t()
  defp generate_span_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end

  @spec maybe_put_meta(map(), atom(), map()) :: map()
  defp maybe_put_meta(acc, key, meta) do
    case Map.get(meta, key) do
      nil -> acc
      val -> Map.put(acc, key, val)
    end
  end
end
