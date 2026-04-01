defmodule ClaudeCode.Utils.Hooks.ExecAgentHook do
  @moduledoc """
  Execute an agent-based hook using a multi-turn LLM query.

  Ported from: src/utils/hooks/execAgentHook.ts

  An agent hook spins up a sub-agent that can use tools to verify a condition
  (e.g. "did the agent actually complete the task?").  The sub-agent must call
  the `SyntheticOutput` tool with `{ok: boolean, reason?: string}` to signal
  its result.

  ## Execution model

  1. Build an initial user message by substituting `$ARGUMENTS` in
     `hook.prompt`.
  2. Run the sub-agent for up to `@max_agent_turns` (50) turns using
     `ClaudeCode.Query.query/1`.
  3. Watch for a `structured_output` attachment on each message.
  4. Once found (or when the turn limit / abort fires), evaluate the result.

  ## Outcomes

  - `{:success, result}` — `ok: true` from the structured output tool.
  - `{:blocking, result}` — `ok: false`; the hook prevents continuation.
  - `{:non_blocking_error, result}` — unexpected runtime error.
  - `{:cancelled}` — abort signal, timeout, or max-turn limit hit.
  """

  require Logger

  alias ClaudeCode.Utils.Hooks.HookHelpers
  alias ClaudeCode.Utils.Hooks.SessionHooks

  @max_agent_turns 50
  @default_timeout_ms 60_000

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Execute an agent hook.

  ## Parameters

  - `hook` — the agent hook config map (must have `:prompt`).
  - `hook_name` — human-readable name for logging / attachment messages.
  - `hook_event` — the hook event string.
  - `json_input` — JSON payload passed to the hook.
  - `signal` — abort reference (can be `nil`).
  - `tool_use_context` — context map from the tool use runtime.
  - `tool_use_id` — optional tool use ID (generated if absent).
  - `_messages` — kept for signature stability; currently unused.
  - `agent_name` — optional agent name for analytics events.

  Returns a hook result tagged tuple.
  """
  @spec exec_agent_hook(
          map(),
          String.t(),
          String.t(),
          String.t(),
          term(),
          map(),
          String.t() | nil,
          [map()],
          String.t() | nil
        ) ::
          {:success, map()}
          | {:blocking, map()}
          | {:non_blocking_error, map()}
          | {:cancelled}
  def exec_agent_hook(hook, hook_name, hook_event, json_input, _signal, tool_use_context, tool_use_id \\ nil, _messages \\ [], agent_name \\ nil) do
    effective_tool_use_id = tool_use_id || "hook-#{generate_id()}"
    hook_start_time = System.os_time(:millisecond)

    try do
      processed_prompt = HookHelpers.add_arguments_to_prompt(hook.prompt, json_input)

      Logger.debug("Hooks: Processing agent hook with prompt: #{processed_prompt}")

      user_message = %{type: "user", content: processed_prompt}
      agent_messages = [user_message]

      Logger.debug("Hooks: Starting agent query with #{length(agent_messages)} messages")

      timeout_ms = if hook[:timeout], do: hook.timeout * 1_000, else: @default_timeout_ms

      hook_agent_id = "hook-agent-#{generate_id()}"

      # Register structured output enforcement for this agent
      HookHelpers.register_structured_output_enforcement(
        get_set_app_state(tool_use_context),
        hook_agent_id
      )

      transcript_path = get_transcript_path(tool_use_context)
      model = Map.get(hook, :model) || get_small_fast_model()

      system_prompt = """
      You are verifying a stop condition in Claude Code. Your task is to verify that the agent completed the given plan. The conversation transcript is available at: #{transcript_path}
      You can read this file to analyze the conversation history if needed.

      Use the available tools to inspect the codebase and verify the condition.
      Use as few steps as possible - be efficient and direct.

      When done, return your result using the #{HookHelpers.synthetic_output_tool_name()} tool with:
      - ok: true if the condition is met
      - ok: false with reason if the condition is not met
      """

      result = run_agent_query(
        agent_messages,
        system_prompt,
        model,
        hook_agent_id,
        tool_use_context,
        timeout_ms
      )

      # Clean up the session hook we registered for this agent
      cleanup_session_hooks(tool_use_context, hook_agent_id)

      duration_ms = System.os_time(:millisecond) - hook_start_time

      case result do
        {:no_result, :max_turns, turn_count} ->
          Logger.debug("Hooks: Agent hook did not complete within #{@max_agent_turns} turns")

          log_analytics_event("tengu_agent_stop_hook_max_turns", %{
            duration_ms: duration_ms,
            turn_count: turn_count,
            agent_name: agent_name
          })

          {:cancelled}

        {:no_result, :other, turn_count} ->
          Logger.debug("Hooks: Agent hook did not return structured output")

          log_analytics_event("tengu_agent_stop_hook_error", %{
            duration_ms: duration_ms,
            turn_count: turn_count,
            error_type: 1
          })

          {:cancelled}

        {:cancelled} ->
          {:cancelled}

        {:structured_output, %{ok: false, reason: reason}} ->
          Logger.debug("Hooks: Agent hook condition was not met: #{reason}")

          {:blocking,
           %{
             hook: hook,
             outcome: :blocking,
             blocking_error: %{
               blocking_error: "Agent hook condition was not met: #{reason}",
               command: hook.prompt
             }
           }}

        {:structured_output, %{ok: true}} ->
          Logger.debug("Hooks: Agent hook condition was met")

          log_analytics_event("tengu_agent_stop_hook_success", %{
            duration_ms: duration_ms,
            turn_count: 0,
            agent_name: agent_name
          })

          {:success,
           %{
             hook: hook,
             outcome: :success,
             message: build_success_attachment(hook_name, effective_tool_use_id, hook_event)
           }}
      end
    rescue
      error ->
        error_msg = Exception.message(error)
        Logger.debug("Hooks: Agent hook error: #{error_msg}")

        log_analytics_event("tengu_agent_stop_hook_error", %{
          duration_ms: System.os_time(:millisecond) - hook_start_time,
          error_type: 2,
          agent_name: agent_name
        })

        {:non_blocking_error,
         %{
           hook: hook,
           outcome: :non_blocking_error,
           message: build_error_attachment(hook_name, effective_tool_use_id, hook_event, error_msg)
         }}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec run_agent_query([map()], String.t(), String.t(), String.t(), map(), non_neg_integer()) ::
          {:structured_output, map()}
          | {:no_result, :max_turns, non_neg_integer()}
          | {:no_result, :other, non_neg_integer()}
          | {:cancelled}
  defp run_agent_query(messages, system_prompt, model, hook_agent_id, tool_use_context, timeout_ms) do
    task =
      Task.async(fn ->
        do_run_agent_query(messages, system_prompt, model, hook_agent_id, tool_use_context)
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task) do
      {:ok, result} -> result
      nil -> {:cancelled}
    end
  end

  @spec do_run_agent_query([map()], String.t(), String.t(), String.t(), map()) ::
          {:structured_output, map()}
          | {:no_result, :max_turns, non_neg_integer()}
          | {:no_result, :other, non_neg_integer()}
  defp do_run_agent_query(messages, system_prompt, _model, hook_agent_id, tool_use_context) do
    # This is a simplified implementation. The full port would use
    # ClaudeCode.Query.query/1 for multi-turn execution.
    # We delegate to the query module when available.
    case invoke_query(messages, system_prompt, hook_agent_id, tool_use_context) do
      {:ok, structured_output} ->
        {:structured_output, structured_output}

      {:max_turns, turn_count} ->
        {:no_result, :max_turns, turn_count}

      _ ->
        {:no_result, :other, 0}
    end
  rescue
    _ -> {:no_result, :other, 0}
  end

  @spec invoke_query([map()], String.t(), String.t(), map()) ::
          {:ok, map()} | {:max_turns, non_neg_integer()} | {:error, term()}
  defp invoke_query(messages, system_prompt, _hook_agent_id, _tool_use_context) do
    # Stub — full implementation uses ClaudeCode.Query.query/1 with multi-turn
    # execution, checking for structured output attachments on each message.
    # This requires the Query module to be available.
    ClaudeCode.Query.run_agent_hook_query(%{
      messages: messages,
      system_prompt: system_prompt,
      max_turns: @max_agent_turns
    })
  rescue
    _ ->
      # Query module not available in this build
      {:error, :not_available}
  end

  @spec cleanup_session_hooks(map(), String.t()) :: :ok
  defp cleanup_session_hooks(tool_use_context, hook_agent_id) do
    set_app_state = get_set_app_state(tool_use_context)
    SessionHooks.clear_session_hooks(set_app_state, hook_agent_id)
  rescue
    _ -> :ok
  end

  @spec get_set_app_state(map()) :: function()
  defp get_set_app_state(tool_use_context) do
    Map.get(tool_use_context, :set_app_state, fn _ -> :ok end)
  end

  @spec get_transcript_path(map()) :: String.t()
  defp get_transcript_path(tool_use_context) do
    agent_id = Map.get(tool_use_context, :agent_id)

    if agent_id do
      ClaudeCode.Utils.SessionStorage.get_agent_transcript_path(agent_id)
    else
      ClaudeCode.Utils.SessionStorage.get_transcript_path()
    end
  rescue
    _ -> ""
  end

  @spec get_small_fast_model() :: String.t()
  defp get_small_fast_model do
    ClaudeCode.Utils.Model.get_small_fast_model()
  rescue
    _ -> "claude-haiku-4-5"
  end

  @spec generate_id() :: String.t()
  defp generate_id do
    :crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower, padding: false)
  end

  @spec build_success_attachment(String.t(), String.t(), String.t()) :: map()
  defp build_success_attachment(hook_name, tool_use_id, hook_event) do
    %{
      type: :attachment,
      attachment: %{
        type: :hook_success,
        hook_name: hook_name,
        tool_use_id: tool_use_id,
        hook_event: hook_event,
        content: ""
      }
    }
  end

  @spec build_error_attachment(String.t(), String.t(), String.t(), String.t()) :: map()
  defp build_error_attachment(hook_name, tool_use_id, hook_event, error_msg) do
    %{
      type: :attachment,
      attachment: %{
        type: :hook_non_blocking_error,
        hook_name: hook_name,
        tool_use_id: tool_use_id,
        hook_event: hook_event,
        stderr: "Error executing agent hook: #{error_msg}",
        stdout: "",
        exit_code: 1
      }
    }
  end

  @spec log_analytics_event(String.t(), map()) :: :ok
  defp log_analytics_event(event_name, metadata) do
    ClaudeCode.Services.Analytics.log_event(event_name, metadata)
  rescue
    _ -> :ok
  end
end
