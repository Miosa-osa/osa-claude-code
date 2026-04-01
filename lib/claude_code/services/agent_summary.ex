defmodule ClaudeCode.Services.AgentSummary do
  @moduledoc """
  Periodic background summarization for coordinator-mode sub-agents.

  Forks the sub-agent's conversation every ~30 seconds to generate a
  1-2 word progress summary (e.g. "Reading runAgent.ts"). The summary is
  stored and can be retrieved for display in the UI.

  ## Design

  - `start_summarization/3` returns a handle (reference) that can be passed
    to `stop_summarization/1`.
  - Scheduling is done on completion (not initiation) to prevent overlapping
    summary rounds.
  - Tools are denied via the `:can_use_tool` callback rather than omitting
    them from the request, so the prompt-cache key remains identical to the
    parent agent's.

  ## Context

  The caller passes `cache_safe_params` which contains a snapshot of the
  parent agent's tool-use context. On each tick, the latest transcript
  messages are retrieved and a fork prompt is built with the current
  conversation state.

  Ported from: src/services/AgentSummary/agentSummary.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Constants ─────────────────────────────────────────────────────────────

  @summary_interval_ms 30_000
  @min_messages_required 3

  # ── Types ─────────────────────────────────────────────────────────────────

  @type task_id :: String.t()
  @type agent_id :: String.t()

  @type cache_safe_params :: %{
          optional(:system_prompt) => String.t(),
          optional(:model) => String.t(),
          optional(:tools) => [map()],
          optional(:thinking) => map(),
          optional(:fork_context_messages) => [map()],
          optional(atom()) => any()
        }

  @type summary_handle :: reference()

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Start periodic summarization for a sub-agent.

  `on_summary` is called with `(task_id, summary_text)` whenever a new summary
  is produced. Returns a `summary_handle()` that can be used to stop the loop.

  The initial summary fires after `@summary_interval_ms` milliseconds.
  """
  @spec start_summarization(
          task_id :: task_id(),
          agent_id :: agent_id(),
          cache_safe_params :: cache_safe_params(),
          on_summary :: (task_id(), String.t() -> any())
        ) :: summary_handle()
  def start_summarization(task_id, agent_id, cache_safe_params, on_summary) do
    ref = make_ref()
    # Drop fork_context_messages from the snapshot — rebuild from transcript each tick
    base_params = Map.delete(cache_safe_params, :fork_context_messages)

    state = %{
      ref: ref,
      task_id: task_id,
      agent_id: agent_id,
      base_params: base_params,
      on_summary: on_summary,
      previous_summary: nil,
      stopped: false
    }

    pid = spawn_link(fn -> schedule_next(state) end)
    Process.put({:agent_summary, ref}, pid)

    Logger.debug("[AgentSummary] Started summarization for task=#{task_id} agent=#{agent_id}")

    ref
  end

  @doc """
  Stop a running summarization loop.

  Sends a stop signal to the background process. Safe to call multiple times.
  """
  @spec stop_summarization(handle :: summary_handle()) :: :ok
  def stop_summarization(ref) do
    case Process.get({:agent_summary, ref}) do
      nil ->
        :ok

      pid ->
        send(pid, :stop)
        Process.delete({:agent_summary, ref})
        :ok
    end
  end

  @doc """
  Return the most recent summary text for the given task, or nil if none exists.
  """
  @spec get_current_summary(task_id :: task_id()) :: String.t() | nil
  def get_current_summary(task_id) do
    case Application.get_env(:claude_code, :agent_summary_store_fn) do
      f when is_function(f, 1) -> f.(task_id)
      _ -> nil
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp schedule_next(state) do
    receive do
      :stop ->
        Logger.debug("[AgentSummary] Stopped for task=#{state.task_id}")
        :ok
    after
      @summary_interval_ms ->
        if state.stopped do
          :ok
        else
          new_state = run_summary(state)
          schedule_next(new_state)
        end
    end
  end

  defp run_summary(state) do
    Logger.debug("[AgentSummary] Timer fired for agent #{state.agent_id}")

    try do
      transcript = load_agent_transcript(state.agent_id)

      if is_nil(transcript) or length(transcript) < @min_messages_required do
        Logger.debug(
          "[AgentSummary] Skipping summary for #{state.task_id}: not enough messages (#{length(transcript || [])})"
        )

        state
      else
        clean_messages = filter_incomplete_tool_calls(transcript)

        fork_params = Map.put(state.base_params, :fork_context_messages, clean_messages)

        Logger.debug(
          "[AgentSummary] Forking for summary, #{length(clean_messages)} messages in context"
        )

        summary_prompt = build_summary_prompt(state.previous_summary)

        case run_forked_agent(fork_params, summary_prompt) do
          {:ok, summary_text} when is_binary(summary_text) and summary_text != "" ->
            Logger.debug("[AgentSummary] Summary result for #{state.task_id}: #{summary_text}")

            store_summary(state.task_id, summary_text)
            state.on_summary.(state.task_id, summary_text)

            Analytics.log_event("tengu_agent_summary_generated", %{
              task_id: state.task_id
            })

            %{state | previous_summary: summary_text}

          _ ->
            state
        end
      end
    rescue
      e ->
        Logger.error("[AgentSummary] Error for #{state.task_id}: #{Exception.message(e)}")
        state
    end
  end

  defp build_summary_prompt(previous_summary) do
    prev_line =
      if previous_summary do
        ~s(\nPrevious: "#{previous_summary}" — say something NEW.\n)
      else
        ""
      end

    """
    Describe your most recent action in 3-5 words using present tense (-ing). Name the file or function, not the branch. Do not use tools.
    #{prev_line}
    Good: "Reading runAgent.ts"
    Good: "Fixing null check in validate.ts"
    Good: "Running auth module tests"
    Good: "Adding retry logic to fetchUser"

    Bad (past tense): "Analyzed the branch diff"
    Bad (too vague): "Investigating the issue"
    Bad (too long): "Reviewing full branch diff and AgentTool.tsx integration"
    Bad (branch name): "Analyzed adam/background-summary branch diff"
    """
    |> String.trim()
  end

  defp run_forked_agent(fork_params, prompt) do
    case Application.get_env(:claude_code, :run_forked_agent_fn) do
      f when is_function(f, 2) ->
        f.(fork_params, prompt)

      _ ->
        # Default stub: calls the query_summary_fn if present
        query_fn = Application.get_env(:claude_code, :query_summary_fn)

        if is_function(query_fn, 2) do
          query_fn.(fork_params, prompt)
        else
          {:ok, nil}
        end
    end
  end

  defp load_agent_transcript(agent_id) do
    case Application.get_env(:claude_code, :get_agent_transcript_fn) do
      f when is_function(f, 1) -> f.(agent_id)
      _ -> nil
    end
  end

  defp filter_incomplete_tool_calls(messages) do
    # Remove messages that contain incomplete tool calls — those at the end
    # of the conversation that have no corresponding tool_result
    case Application.get_env(:claude_code, :filter_incomplete_tool_calls_fn) do
      f when is_function(f, 1) -> f.(messages)
      _ -> messages
    end
  end

  defp store_summary(task_id, summary_text) do
    case Application.get_env(:claude_code, :store_agent_summary_fn) do
      f when is_function(f, 2) -> f.(task_id, summary_text)
      _ -> :ok
    end
  end
end
