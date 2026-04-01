defmodule ClaudeCode.Agent.Server do
  @moduledoc """
  GenServer that owns a single sub-agent's query loop.

  Ported from: src/tools/AgentTool/runAgent.ts (the async generator loop)

  One `Agent.Server` is created per Agent tool call.  It lives under
  `ClaudeCode.Agent.Supervisor` (a `DynamicSupervisor`) and is therefore
  independent of — and outlives the caller for — background agents.

  ## Lifecycle

  ```
  start_link(config)
    → GenServer.init   — registers in AgentRegistry; builds initial state
    → handle_continue(:run_query)
        → run_query_loop/1   — iterates query turns
            → ClaudeCode.Query.Engine.submit_message/3
        → on finish: sends {:agent_done, text} to caller (if sync)
                     OR writes output file (if background)
        → terminates normally
  ```

  ## State fields

  | Field | Purpose |
  |---|---|
  | `agent_id` | Unique ID — also the Registry key |
  | `caller` | `pid()` or `nil`.  Sync agents reply to their spawner; background agents reply to no one. |
  | `config` | Full spawn config map from `ClaudeCode.Tools.Agent.execute/2` |
  | `engine` | `ClaudeCode.Query.Engine.t()` — holds the conversation state |
  | `status` | `:running` | `:done` | `:error` |
  | `result` | Final text output |
  | `error` | Error reason (if any) |
  | `started_at` | Monotonic start time in ms |
  """

  use GenServer, restart: :temporary

  alias ClaudeCode.AgentRegistry
  alias ClaudeCode.Query.Engine

  require Logger

  # ── Types ────────────────────────────────────────────────────────────────

  @type status :: :running | :done | :error

  @type t :: %{
          agent_id: String.t(),
          caller: pid() | nil,
          config: map(),
          engine: Engine.t() | nil,
          status: status(),
          result: String.t() | nil,
          error: term() | nil,
          started_at: integer()
        }

  # ── Public API ───────────────────────────────────────────────────────────

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(config) do
    GenServer.start_link(__MODULE__, config)
  end

  @doc """
  Return the current status of a running agent by its ID.

  Returns `{:ok, status_map}` or `{:error, :not_found}`.
  """
  @spec get_status(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_status(agent_id) do
    case Registry.lookup(AgentRegistry, agent_id) do
      [{pid, _}] -> {:ok, GenServer.call(pid, :get_status)}
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Deliver a message to a running agent (used by SendMessage tool).

  The message is appended to the agent's conversation as a user turn, which
  is picked up at the next query loop iteration.
  """
  @spec deliver_message(String.t(), String.t()) :: :ok | {:error, :not_found | :not_running}
  def deliver_message(agent_id, message) do
    case Registry.lookup(AgentRegistry, agent_id) do
      [{pid, _}] -> GenServer.call(pid, {:deliver_message, message})
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Request graceful shutdown of a running agent.

  The agent finishes its current query turn then stops; it does not abandon
  a turn mid-stream.
  """
  @spec shutdown(String.t()) :: :ok | {:error, :not_found}
  def shutdown(agent_id) do
    case Registry.lookup(AgentRegistry, agent_id) do
      [{pid, _}] ->
        GenServer.cast(pid, :shutdown)
        :ok

      [] ->
        {:error, :not_found}
    end
  end

  # ── GenServer callbacks ──────────────────────────────────────────────────

  @impl GenServer
  def init(config) do
    agent_id = Map.fetch!(config, :agent_id)

    # Register in the agent registry so SendMessage can find us by ID.
    # Also register by name if one was provided.
    {:ok, _} = Registry.register(AgentRegistry, agent_id, %{status: :running})

    if name = Map.get(config, :name) do
      Registry.register(AgentRegistry, "name:#{name}", %{agent_id: agent_id})
    end

    state = %{
      agent_id: agent_id,
      caller: Map.get(config, :caller),
      config: config,
      engine: nil,
      status: :running,
      result: nil,
      error: nil,
      started_at: System.monotonic_time(:millisecond),
      # Messages queued by SendMessage while the agent is mid-turn.
      pending_messages: [],
      # Set to true by :shutdown cast; loop checks this between turns.
      shutdown_requested: false
    }

    {:ok, state, {:continue, :run_query}}
  end

  @impl GenServer
  def handle_continue(:run_query, state) do
    state = run_query_loop(state)
    {:noreply, state}
  end

  @impl GenServer
  def handle_call(:get_status, _from, state) do
    status_map = %{
      agent_id: state.agent_id,
      status: state.status,
      result: state.result,
      error: state.error,
      duration_ms: System.monotonic_time(:millisecond) - state.started_at
    }

    {:reply, status_map, state}
  end

  def handle_call({:deliver_message, message}, _from, state) do
    case state.status do
      :running ->
        new_state = Map.update!(state, :pending_messages, &[message | &1])
        {:reply, :ok, new_state}

      _ ->
        {:reply, {:error, :not_running}, state}
    end
  end

  @impl GenServer
  def handle_cast(:shutdown, state) do
    {:noreply, %{state | shutdown_requested: true}}
  end

  # ── Private: query loop ──────────────────────────────────────────────────

  # Builds the Engine config from spawn config, runs one or more turns until
  # the agent finishes, then notifies the caller (sync) or writes output (bg).
  defp run_query_loop(state) do
    config = state.config
    parent_ctx = Map.get(config, :parent_context, %{})

    engine_config = build_engine_config(config, parent_ctx)

    case Engine.new(engine_config) do
      {:error, reason} ->
        handle_agent_error(state, reason)

      {:ok, engine} ->
        state = %{state | engine: engine}
        run_turns(state)
    end
  end

  defp run_turns(state) do
    config = state.config

    # Check for graceful shutdown between turns.
    if state.shutdown_requested do
      finish_agent(state, "Agent received shutdown request before first turn")
    else
      prompt = config.prompt

      case Engine.submit_message(state.engine, prompt) do
        {:ok, engine, messages} ->
          result = extract_final_text(messages)
          new_engine = engine

          # Drain pending messages — any messages queued by SendMessage while
          # we were processing this turn are injected now as additional turns.
          {final_result, final_engine} =
            drain_pending_messages(state.pending_messages, result, new_engine)

          finish_agent(%{state | engine: final_engine, pending_messages: []}, final_result)

        {:error, reason} ->
          handle_agent_error(state, reason)
      end
    end
  end

  # Deliver any messages queued by SendMessage during the previous turn by
  # running additional turns for each pending message in FIFO order.
  defp drain_pending_messages([], current_result, engine), do: {current_result, engine}

  defp drain_pending_messages(pending, _current_result, engine) do
    # pending is stored in reverse order (newest first) so we reverse it.
    messages = Enum.reverse(pending)

    Enum.reduce(messages, {nil, engine}, fn msg, {_acc_result, acc_engine} ->
      case Engine.submit_message(acc_engine, msg) do
        {:ok, new_engine, turn_messages} ->
          {extract_final_text(turn_messages), new_engine}

        {:error, _reason} ->
          # On error in a follow-up turn we stop draining and keep the last
          # good result.
          {_acc_result, acc_engine}
      end
    end)
  end

  # Called when the agent completes successfully.
  defp finish_agent(state, result_text) do
    state = %{state | status: :done, result: result_text}

    # Write output file for background agents (polled by parent via ReadFile).
    if is_nil(state.caller) do
      write_output_file(state)
    else
      # Notify the blocking caller.
      send(state.caller, {:agent_done, result_text})
    end

    state
  end

  # Called when the agent encounters an unrecoverable error.
  defp handle_agent_error(state, reason) do
    Logger.error("[Agent.Server #{state.agent_id}] error: #{inspect(reason)}")
    state = %{state | status: :error, error: reason}

    if is_nil(state.caller) do
      write_output_file(state)
    else
      send(state.caller, {:agent_error, reason})
    end

    state
  end

  # ── Private: output file ──────────────────────────────────────────────────

  # Background agents persist their result to disk so the parent can read it
  # with FileRead or Bash without needing to poll the process directly.
  defp write_output_file(state) do
    output_path = task_output_path(state.agent_id)
    :ok = File.mkdir_p!(Path.dirname(output_path))

    payload =
      Jason.encode!(%{
        "agent_id" => state.agent_id,
        "status" => Atom.to_string(state.status),
        "result" => state.result,
        "error" => if(state.error, do: format_error(state.error), else: nil),
        "duration_ms" => System.monotonic_time(:millisecond) - state.started_at
      })

    File.write!(output_path, payload)
  end

  # ── Private: engine config builder ────────────────────────────────────────

  defp build_engine_config(config, parent_ctx) do
    parent_opts = Map.get(parent_ctx, :options, %{})

    # Model: explicit override → parent's model → default.
    model =
      case Map.get(config, :model) do
        nil -> Map.get(parent_opts, :model, "claude-sonnet-4-5")
        alias_str -> resolve_model_alias(alias_str)
      end

    # Inherit the parent's auth; agents never have their own credentials.
    auth = Map.get(parent_opts, :auth) || ClaudeCode.Services.API.Auth.from_env()

    # Build the tool list for the sub-agent.  Async agents get a filtered set
    # (no interactive tools); sync agents mirror the parent's set minus the
    # Agent-disallowed tools.
    tools = ClaudeCode.ToolRegistry.tool_definitions_for_agent()

    # Permission mode defaults to :accept_edits so background agents don't
    # hang on permission prompts.
    permission_mode = Map.get(config, :permission_mode, :accept_edits)

    base_config = %{
      auth: auth,
      model: model,
      tools: tools,
      working_directory: Map.get(config, :working_directory, "."),
      permission_mode: permission_mode,
      verbose: Map.get(parent_opts, :verbose, false),
      is_non_interactive_session: true
    }

    # Inherit custom / append system prompts from parent when set.
    base_config
    |> maybe_put(:custom_system_prompt, Map.get(parent_opts, :custom_system_prompt))
    |> maybe_put(:append_system_prompt, Map.get(parent_opts, :append_system_prompt))
  end

  # ── Private: helpers ──────────────────────────────────────────────────────

  defp extract_final_text(messages) do
    messages
    |> Enum.filter(fn
      {:assistant, _} -> true
      _ -> false
    end)
    |> List.last()
    |> case do
      {:assistant, msg} -> extract_text_content(msg)
      nil -> ""
    end
  end

  defp extract_text_content(%{"content" => content}) when is_list(content) do
    content
    |> Enum.filter(&(Map.get(&1, "type") == "text"))
    |> Enum.map_join("\n", &Map.get(&1, "text", ""))
  end

  defp extract_text_content(%{"content" => text}) when is_binary(text), do: text
  defp extract_text_content(_), do: ""

  defp resolve_model_alias("opus"), do: "claude-opus-4-5"
  defp resolve_model_alias("sonnet"), do: "claude-sonnet-4-5"
  defp resolve_model_alias("haiku"), do: "claude-haiku-4-5"
  defp resolve_model_alias(other), do: other

  defp task_output_path(agent_id) do
    base = System.get_env("CLAUDE_CODE_TASK_OUTPUT_DIR", "/tmp/claude_code/tasks")
    Path.join(base, "#{agent_id}.output.json")
  end

  defp format_error(%{message: msg}) when is_binary(msg), do: msg
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
