defmodule ClaudeCode.Services.ToolExecution do
  @moduledoc """
  Tool execution orchestration for the Claude Code agent loop.

  Handles:
  - Executing tools from API response content blocks (tool_use blocks)
  - Partitioning tool calls into concurrency-safe and serial batches
  - Pre-tool and post-tool hook pipelines (allow / deny / ask / block)
  - Permission resolution: hook decisions, rule-based checks, user prompts
  - Progress reporting via caller-supplied callback
  - Tool result accumulation into API-ready `tool_result` blocks

  ## Concurrency model

  Tool calls in a single assistant turn are partitioned into batches.
  A batch is either:
    - A single non-concurrency-safe tool (executed serially)
    - One or more consecutive concurrency-safe tools (executed in parallel)

  The partition preserves the order of serial batches so context updates
  from earlier tools are visible to later ones.

  Maximum parallel tool concurrency is controlled by
  `CLAUDE_CODE_MAX_TOOL_USE_CONCURRENCY` (default 10).

  ## Hook pipeline

  For every tool call the pipeline is:
    1. `run_pre_tool_hooks/3`  — may allow, deny, ask, or update input
    2. Permission resolution   — rule-based overrides, user prompt if needed
    3. Execute tool
    4. `run_post_tool_hooks/4` — may augment or override output
    5. On failure, `run_post_tool_failure_hooks/4`

  Ported from: src/services/tools/toolExecution.ts,
               src/services/tools/toolHooks.ts,
               src/services/tools/toolOrchestration.ts (1 745 LOC)
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  @default_max_concurrency 10
  @hook_timing_display_threshold_ms 500

  # ── Types ──────────────────────────────────────────────────────────────

  @typedoc "A single tool-use block as returned by the Anthropic API."
  @type tool_use_block :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:input) => map()
        }

  @typedoc "Result of a hook stage for permission resolution."
  @type hook_permission_result ::
          %{behavior: :allow, updated_input: map() | nil, decision_reason: map()}
          | %{behavior: :deny, message: String.t(), decision_reason: map()}
          | %{
              behavior: :ask,
              message: String.t(),
              updated_input: map() | nil,
              decision_reason: map()
            }

  @typedoc "A resolved permission decision."
  @type permission_decision ::
          %{behavior: :allow}
          | %{behavior: :deny, message: String.t()}

  @typedoc "One accumulated result from executing a batch of tools."
  @type tool_result :: %{
          required(:type) => :tool_result,
          required(:tool_use_id) => String.t(),
          required(:content) => [map()] | String.t(),
          optional(:is_error) => boolean()
        }

  @typedoc "Progress event emitted during tool execution."
  @type progress_event ::
          {:tool_started, tool_use_id :: String.t(), tool_name :: String.t()}
          | {:tool_finished, tool_use_id :: String.t(), tool_name :: String.t(),
             duration_ms :: non_neg_integer()}
          | {:tool_denied, tool_use_id :: String.t(), tool_name :: String.t(),
             reason :: String.t()}
          | {:hook_message, tool_use_id :: String.t(), message :: map()}

  @typedoc """
  Context threaded through tool execution — contains the active tool registry,
  permission callbacks, MCP client list, and session-scoped state.
  """
  @type execution_context :: %{
          required(:tools) => [map()],
          optional(:mcp_clients) => [map()],
          optional(:permission_mode) => :default | :acceptEdits | :plan | :bypassPermissions,
          optional(:abort_signal) => reference() | nil,
          optional(:query_tracking) => %{chain_id: String.t(), depth: non_neg_integer()} | nil
        }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Execute a list of tool-use blocks from an assistant message.

  Returns `{:ok, results, updated_context}` where `results` is a list of
  `tool_result` maps ready to be included in the next user message.

  Progress events are delivered to the optional `progress_cb` callback:
  `progress_cb.(event :: progress_event())`.

  ## Options

    * `:max_concurrency` — override max parallel tool executions (default 10)
    * `:can_use_tool` — `(tool, input, context) -> permission_decision()` callback
    * `:progress_cb` — `(progress_event()) -> any()` side-effect callback
  """
  @spec run_tools(
          tool_use_blocks :: [tool_use_block()],
          context :: execution_context(),
          opts :: keyword()
        ) :: {:ok, [tool_result()], execution_context()} | {:error, term()}
  def run_tools(tool_use_blocks, context, opts \\ []) do
    max_concurrency = Keyword.get(opts, :max_concurrency, max_concurrency_from_env())
    can_use_tool = Keyword.get(opts, :can_use_tool, &default_allow_all/3)
    progress_cb = Keyword.get(opts, :progress_cb, fn _event -> :ok end)

    batches = partition_tool_calls(tool_use_blocks, context)

    {results, final_context} =
      Enum.reduce(batches, {[], context}, fn batch, {acc_results, ctx} ->
        {batch_results, new_ctx} =
          execute_batch(batch, ctx, can_use_tool, progress_cb, max_concurrency)

        {acc_results ++ batch_results, new_ctx}
      end)

    {:ok, results, final_context}
  rescue
    e ->
      Logger.error("[ToolExecution] Unexpected error: #{Exception.message(e)}")
      {:error, e}
  end

  @doc """
  Execute a single tool call with full hook pipeline.

  Returns `{:ok, tool_result, context_modifier}` or `{:error, reason}`.
  `context_modifier` is a function `(context) -> context` to apply after execution.
  """
  @spec run_tool_use(
          tool_use :: tool_use_block(),
          context :: execution_context(),
          can_use_tool :: function(),
          progress_cb :: function()
        ) :: {:ok, tool_result(), context_modifier :: function()} | {:error, term()}
  def run_tool_use(tool_use, context, can_use_tool, progress_cb \\ fn _ -> :ok end) do
    tool_name = tool_use.name
    tool_use_id = tool_use.id
    t0 = System.monotonic_time(:millisecond)

    progress_cb.({:tool_started, tool_use_id, tool_name})

    with {:ok, tool} <- find_tool(tool_name, context),
         {:ok, validated_input} <- validate_input(tool, tool_use.input),
         {:ok, pre_result} <- run_pre_tool_hooks(context, tool, validated_input, tool_use_id),
         {:ok, permission, effective_input} <-
           resolve_permission(pre_result, tool, validated_input, context, can_use_tool),
         :allowed <- check_permission(permission, tool_use_id, tool_name, progress_cb),
         {:ok, raw_output} <- execute_tool(tool, effective_input, context),
         {:ok, final_output} <-
           run_post_tool_hooks(context, tool, tool_use_id, effective_input, raw_output) do
      duration_ms = System.monotonic_time(:millisecond) - t0
      progress_cb.({:tool_finished, tool_use_id, tool_name, duration_ms})

      Analytics.log_event("tengu_tool_use_success", %{
        tool_name: sanitize_tool_name(tool_name),
        duration: duration_ms
      })

      result = build_tool_result(tool_use_id, final_output, false)
      {:ok, result, &Function.identity/1}
    else
      {:denied, message} ->
        duration_ms = System.monotonic_time(:millisecond) - t0
        progress_cb.({:tool_denied, tool_use_id, tool_name, message})

        Analytics.log_event("tengu_tool_use_error", %{
          tool_name: sanitize_tool_name(tool_name),
          error: "permission_denied",
          duration: duration_ms
        })

        result = build_tool_result(tool_use_id, message, true)
        {:ok, result, &Function.identity/1}

      {:error, reason} ->
        duration_ms = System.monotonic_time(:millisecond) - t0

        error_str = format_error(reason)

        _post_failure_result =
          run_post_tool_failure_hooks(context, tool_use_id, tool_name, error_str)

        Analytics.log_event("tengu_tool_use_error", %{
          tool_name: sanitize_tool_name(tool_name),
          error: classify_error(reason),
          duration: duration_ms
        })

        result = build_tool_result(tool_use_id, error_str, true)
        {:ok, result, &Function.identity/1}
    end
  end

  # ── Permission resolution ───────────────────────────────────────────────

  @doc """
  Resolve a PreToolUse hook's permission result into a final PermissionDecision.

  Hook `allow` does NOT bypass settings.json deny/ask rules — rule-based
  checks still apply. Hook `deny` is always final.
  """
  @spec resolve_hook_permission_decision(
          hook_result :: hook_permission_result() | nil,
          tool :: map(),
          input :: map(),
          context :: execution_context(),
          can_use_tool :: function()
        ) :: {:ok, permission_decision(), effective_input :: map()}
  def resolve_hook_permission_decision(nil, tool, input, context, can_use_tool) do
    decision = can_use_tool.(tool, input, context)
    {:ok, decision, input}
  end

  def resolve_hook_permission_decision(%{behavior: :deny} = hook_result, _tool, input, _ctx, _f) do
    {:ok, hook_result, input}
  end

  def resolve_hook_permission_decision(%{behavior: :allow} = hook_result, tool, input, ctx, f) do
    effective_input = hook_result[:updated_input] || input

    case check_rule_based_permissions(tool, effective_input, ctx) do
      nil ->
        {:ok, hook_result, effective_input}

      %{behavior: :deny} = deny_rule ->
        {:ok, deny_rule, effective_input}

      %{behavior: :ask} ->
        decision = f.(tool, effective_input, ctx)
        {:ok, decision, effective_input}
    end
  end

  def resolve_hook_permission_decision(%{behavior: :ask} = hook_result, tool, input, ctx, f) do
    effective_input = hook_result[:updated_input] || input
    decision = f.(tool, effective_input, ctx)
    {:ok, decision, effective_input}
  end

  # ── Hook runners ────────────────────────────────────────────────────────

  @doc """
  Run PreToolUse hooks and return a permission result (or nil for normal flow).

  Returns one of:
  - `{:ok, nil}` — no hook fired, proceed with normal permission flow
  - `{:ok, hook_permission_result()}` — hook made a decision
  - `{:stop, reason}` — hook requested execution stop
  - `{:error, term()}` — hook pipeline errored
  """
  @spec run_pre_tool_hooks(
          context :: execution_context(),
          tool :: map(),
          input :: map(),
          tool_use_id :: String.t()
        ) ::
          {:ok, hook_permission_result() | nil}
          | {:stop, reason :: String.t()}
          | {:error, term()}
  def run_pre_tool_hooks(context, tool, input, tool_use_id) do
    hooks = get_pre_tool_hooks(context, tool.name)
    run_hook_chain(hooks, tool, input, tool_use_id, context, :pre)
  end

  @doc """
  Run PostToolUse hooks and return the (possibly updated) output.
  """
  @spec run_post_tool_hooks(
          context :: execution_context(),
          tool :: map(),
          tool_use_id :: String.t(),
          input :: map(),
          output :: term()
        ) :: {:ok, term()}
  def run_post_tool_hooks(context, tool, tool_use_id, input, output) do
    hooks = get_post_tool_hooks(context, tool.name)
    run_post_hook_chain(hooks, tool, tool_use_id, input, output, context)
  end

  @doc """
  Run PostToolUseFailure hooks when a tool call errors.
  """
  @spec run_post_tool_failure_hooks(
          context :: execution_context(),
          tool_use_id :: String.t(),
          tool_name :: String.t(),
          error :: String.t()
        ) :: :ok
  def run_post_tool_failure_hooks(context, tool_use_id, tool_name, error) do
    hooks = get_post_tool_failure_hooks(context, tool_name)

    Enum.each(hooks, fn hook ->
      try do
        hook.(tool_name, tool_use_id, error, context)
      rescue
        e ->
          Logger.warning("[ToolExecution] Post-failure hook error: #{Exception.message(e)}")
      end
    end)

    :ok
  end

  # ── Error classification ────────────────────────────────────────────────

  @doc """
  Classify a tool execution error into a telemetry-safe string.

  Mirrors TypeScript `classifyToolError` — returns a stable label rather than
  a potentially-minified constructor name.
  """
  @spec classify_error(error :: term()) :: String.t()
  def classify_error(error) when is_binary(error), do: String.slice(error, 0, 60)

  def classify_error(%{__struct__: struct_name} = e) do
    base = to_string(struct_name) |> String.split(".") |> List.last()

    cond do
      Map.has_key?(e, :errno_code) and is_binary(e.errno_code) ->
        "Error:#{e.errno_code}"

      String.length(base) > 3 ->
        String.slice(base, 0, 60)

      true ->
        "Error"
    end
  end

  def classify_error(_), do: "UnknownError"

  # ── Private helpers ─────────────────────────────────────────────────────

  defp max_concurrency_from_env do
    System.get_env("CLAUDE_CODE_MAX_TOOL_USE_CONCURRENCY")
    |> case do
      nil -> @default_max_concurrency
      s -> String.to_integer(s)
    end
  rescue
    _ -> @default_max_concurrency
  end

  defp default_allow_all(_tool, _input, _context), do: %{behavior: :allow}

  # Partition a flat list of tool calls into concurrency-safe and serial batches.
  # Consecutive concurrency-safe tools are grouped into a single parallel batch.
  defp partition_tool_calls(tool_use_blocks, context) do
    Enum.reduce(tool_use_blocks, [], fn tool_use, acc ->
      safe? = concurrency_safe?(tool_use, context)

      case acc do
        [%{concurrent: true, blocks: blocks} | rest] when safe? ->
          [%{concurrent: true, blocks: blocks ++ [tool_use]} | rest]

        _ ->
          [%{concurrent: safe?, blocks: [tool_use]} | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp concurrency_safe?(tool_use, context) do
    case find_tool(tool_use.name, context) do
      {:ok, tool} ->
        input = tool_use.input

        case validate_input(tool, input) do
          {:ok, validated} ->
            is_safe =
              tool[:is_concurrency_safe]

            cond do
              is_function(is_safe, 1) -> is_safe.(validated)
              is_boolean(is_safe) -> is_safe
              true -> false
            end

          _ ->
            false
        end

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp execute_batch(%{concurrent: true, blocks: blocks}, context, can_use_tool, progress_cb, max_concurrency) do
    stream_results =
      blocks
      |> Task.async_stream(
        fn tool_use ->
          run_tool_use(tool_use, context, can_use_tool, progress_cb)
        end,
        max_concurrency: max_concurrency,
        timeout: :infinity
      )
      |> Enum.to_list()

    tasks =
      Enum.zip(blocks, stream_results)
      |> Enum.map(fn
        {_tool_use, {:ok, {:ok, result, _modifier}}} ->
          result

        {tool_use, {:ok, {:error, reason}}} ->
          Logger.warning("[ToolExecution] Batch tool error: #{inspect(reason)}")
          build_tool_result(tool_use.id, "Tool execution failed", true)

        {tool_use, {:exit, reason}} ->
          Logger.warning("[ToolExecution] Batch task exited: #{inspect(reason)}")
          build_tool_result(tool_use.id, "Tool execution failed", true)
      end)

    {tasks, context}
  end

  defp execute_batch(%{concurrent: false, blocks: blocks}, context, can_use_tool, progress_cb, _) do
    {reversed_results, final_ctx} =
      Enum.reduce(blocks, {[], context}, fn tool_use, {acc, ctx} ->
        case run_tool_use(tool_use, ctx, can_use_tool, progress_cb) do
          {:ok, result, modifier} ->
            {[result | acc], modifier.(ctx)}

          {:error, _reason} ->
            error_result = build_tool_result(tool_use.id, "Tool execution failed", true)
            {[error_result | acc], ctx}
        end
      end)

    {Enum.reverse(reversed_results), final_ctx}
  end

  defp find_tool(name, context) do
    tools = context[:tools] || []

    case Enum.find(tools, fn t -> t[:name] == name end) do
      nil -> {:error, "No such tool available: #{sanitize_tool_name(name)}"}
      tool -> {:ok, tool}
    end
  end

  defp validate_input(tool, input) do
    case tool[:validate_input] do
      nil -> {:ok, input}
      f when is_function(f, 1) -> f.(input)
    end
  end

  defp execute_tool(tool, input, context) do
    case tool[:call] do
      nil ->
        {:error, "Tool #{tool[:name]} has no :call function"}

      f when is_function(f, 2) ->
        {:ok, f.(input, context)}

      f when is_function(f, 1) ->
        {:ok, f.(input)}
    end
  rescue
    e -> {:error, e}
  end

  defp check_permission(%{behavior: :deny} = p, tool_use_id, tool_name, progress_cb) do
    msg = p[:message] || "Permission denied"
    progress_cb.({:tool_denied, tool_use_id, tool_name, msg})
    {:denied, msg}
  end

  defp check_permission(%{behavior: :allow}, _id, _name, _cb), do: :allowed
  defp check_permission(_, _id, _name, _cb), do: :allowed

  defp resolve_permission(pre_result, tool, input, context, can_use_tool) do
    case pre_result do
      nil ->
        decision = can_use_tool.(tool, input, context)
        {:ok, decision, input}

      {:stop, _} = stop ->
        stop

      {:ok, hook_result} ->
        resolve_hook_permission_decision(hook_result, tool, input, context, can_use_tool)
    end
  end

  defp run_hook_chain([], _tool, _input, _id, _ctx, _phase), do: {:ok, nil}

  defp run_hook_chain(hooks, tool, input, tool_use_id, context, :pre) do
    Enum.reduce_while(hooks, {:ok, nil}, fn hook, {:ok, acc_result} ->
      try do
        case hook.(tool.name, tool_use_id, input, context) do
          %{permission_behavior: behavior} = r ->
            decision = %{
              behavior: behavior,
              message: r[:message] || "Hook decision",
              updated_input: r[:updated_input],
              decision_reason: %{type: :hook, hook_name: "PreToolUse:#{tool.name}"}
            }

            {:halt, {:ok, decision}}

          %{prevent_continuation: true} = r ->
            {:halt, {:stop, r[:stop_reason] || "Hook stopped execution"}}

          _other ->
            {:cont, {:ok, acc_result}}
        end
      rescue
        e ->
          Logger.warning("[ToolExecution] Pre-hook error: #{Exception.message(e)}")
          {:cont, {:ok, acc_result}}
      end
    end)
  end

  defp run_post_hook_chain([], _tool, _id, _input, output, _ctx), do: {:ok, output}

  defp run_post_hook_chain(hooks, tool, tool_use_id, input, output, context) do
    Enum.reduce_while(hooks, {:ok, output}, fn hook, {:ok, current_output} ->
      try do
        case hook.(tool.name, tool_use_id, input, current_output, context) do
          %{updated_output: new_output} ->
            {:cont, {:ok, new_output}}

          %{prevent_continuation: true} ->
            {:halt, {:ok, current_output}}

          _ ->
            {:cont, {:ok, current_output}}
        end
      rescue
        e ->
          Logger.warning("[ToolExecution] Post-hook error: #{Exception.message(e)}")
          {:cont, {:ok, current_output}}
      end
    end)
  end

  defp get_pre_tool_hooks(context, _tool_name) do
    (context[:hooks] || %{})
    |> Map.get(:pre_tool_use, [])
  end

  defp get_post_tool_hooks(context, _tool_name) do
    (context[:hooks] || %{})
    |> Map.get(:post_tool_use, [])
  end

  defp get_post_tool_failure_hooks(context, _tool_name) do
    (context[:hooks] || %{})
    |> Map.get(:post_tool_use_failure, [])
  end

  defp check_rule_based_permissions(tool, input, context) do
    tool_name = tool[:name] || ""
    input_str = if is_binary(input), do: input, else: inspect(input)
    perm_context = Map.take(context, [:working_dirs, :session_id])

    case ClaudeCode.Permissions.Server.check_permission(tool_name, input_str, perm_context) do
      :allow -> nil
      :deny -> %{behavior: :deny, message: "Denied by permission rule"}
      {:ask, reason} -> %{behavior: :ask, message: reason}
    end
  end

  defp build_tool_result(tool_use_id, content, is_error) do
    base = %{type: :tool_result, tool_use_id: tool_use_id, content: content}
    if is_error, do: Map.put(base, :is_error, true), else: base
  end

  defp format_error(e) when is_binary(e), do: e
  defp format_error(e), do: inspect(e)

  defp sanitize_tool_name(name) when is_binary(name) do
    if String.starts_with?(name, "mcp__"), do: "mcp", else: name
  end

  defp sanitize_tool_name(name), do: inspect(name)

  @doc false
  # Hook timing threshold in milliseconds below which we suppress inline display.
  def hook_timing_display_threshold_ms, do: @hook_timing_display_threshold_ms
end
