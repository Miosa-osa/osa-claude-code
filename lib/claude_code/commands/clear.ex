defmodule ClaudeCode.Commands.Clear do
  @moduledoc """
  Clear command — clears conversation history and frees up context.

  Ported from:
    src/commands/clear/index.ts        (metadata)
    src/commands/clear/clear.ts        (entry point — calls clearConversation)
    src/commands/clear/conversation.ts (conversation clear logic)
    src/commands/clear/caches.ts       (cache clearing utilities)

  ## Behaviour

  When executed the command:

  1. Fires `SessionEnd` hooks (bounded by `session_end_timeout_ms`, default
     1500 ms).
  2. Logs a cache-eviction hint for the last in-flight request (used by the
     inference layer to release prompt-cache slots).
  3. Collects running background tasks whose state should survive the clear
     (tasks with `is_backgrounded != false`).
  4. Clears the message list.
  5. Clears all session-scoped caches (file suggestions, commands, skills,
     system-prompt injection, git caches, image store, MCP state, etc.).
     Per-agent state for preserved background tasks is retained.
  6. Resets the working directory to the original CWD.
  7. Clears the `read_file_state` cache and discovered-skill name sets.
  8. Strips non-preserved tasks from app state. Kills running foreground
     tasks (aborts abort-controllers, kills shell commands).
  9. Clears plan slugs, session metadata (title, tag, agent name).
  10. Generates a new session ID (old session ID is set as parent for
      analytics lineage tracking).
  11. Fires `SessionStart` hooks after the clear. If hooks produce messages,
      those messages seed the new empty conversation.

  ## Return value

  Returns `{:ok, %{new_session_id: uuid, hook_messages: [...]}}`.
  The calling layer is responsible for updating shared state (messages,
  app_state, conversation_id, etc.) using the callbacks provided in
  `context`.
  """

  @behaviour ClaudeCode.Commands.Command

  require Logger

  alias ClaudeCode.Utils.SessionStorage

  # Default timeout for SessionEnd hooks (matches TypeScript 1500 ms).
  @default_session_end_timeout_ms 1_500

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/clear"

  @impl true
  def description, do: "Clear conversation history and free up context"

  @impl true
  def aliases, do: ["reset", "new"]

  @impl true
  def execute(_args, context) do
    session_end_timeout =
      context
      |> Map.get(:session_end_timeout_ms, @default_session_end_timeout_ms)

    # 1. Fire SessionEnd hooks (best-effort, bounded by timeout).
    run_session_end_hooks(context, session_end_timeout)

    # 2. Log cache-eviction hint (analytics, non-blocking).
    maybe_log_cache_eviction(context)

    # 3. Collect preserved background task agent IDs.
    {preserved_agent_ids, preserved_local_agents} = collect_preserved_tasks(context)

    # 4-8. Clear messages and caches via context callbacks.
    clear_messages(context)
    clear_session_caches(context, preserved_agent_ids)
    reset_working_directory(context)
    clear_app_state(context, preserved_agent_ids, preserved_local_agents)

    # 9. Clear session metadata (title, tag, agent name).
    clear_session_metadata(context)

    # 10. Generate new session ID.
    new_session_id = generate_uuid()
    notify_new_session(context, new_session_id)

    # 11. Fire SessionStart hooks after clearing.
    hook_messages = run_session_start_hooks(context)
    if hook_messages != [] do
      set_messages(context, hook_messages)
    end

    {:ok, %{new_session_id: new_session_id, hook_messages: hook_messages}}
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp run_session_end_hooks(context, timeout_ms) do
    case Map.get(context, :run_session_end_hooks) do
      nil -> :ok
      hook_fn when is_function(hook_fn) ->
        task = Task.async(fn -> hook_fn.(:clear) end)
        case Task.yield(task, timeout_ms) || Task.shutdown(task) do
          {:ok, _} -> :ok
          _ -> Logger.debug("SessionEnd hooks timed out or were not completed")
        end
    end
  end

  defp maybe_log_cache_eviction(context) do
    case Map.get(context, :last_request_id) do
      nil -> :ok
      request_id ->
        Logger.debug("Cache eviction hint: conversation_clear, last_request_id=#{request_id}")
    end
  end

  defp collect_preserved_tasks(context) do
    tasks = get_in(context, [:app_state, :tasks]) || %{}

    {agent_ids, local_agents} =
      Enum.reduce(tasks, {MapSet.new(), []}, fn {_task_id, task}, {ids, agents} ->
        if should_kill_task?(task) do
          {ids, agents}
        else
          new_ids = case Map.get(task, :agent_id) do
            nil -> ids
            agent_id -> MapSet.put(ids, agent_id)
          end
          new_agents = if Map.get(task, :type) == :local_agent, do: [task | agents], else: agents
          {new_ids, new_agents}
        end
      end)

    {agent_ids, local_agents}
  end

  defp should_kill_task?(task) do
    Map.get(task, :is_backgrounded) == false
  end

  defp clear_messages(context) do
    case Map.get(context, :set_messages) do
      nil -> :ok
      set_fn when is_function(set_fn) -> set_fn.([])
    end
  end

  defp set_messages(context, messages) do
    case Map.get(context, :set_messages) do
      nil -> :ok
      set_fn when is_function(set_fn) -> set_fn.(messages)
    end
  end

  defp clear_session_caches(context, _preserved_agent_ids) do
    # Notify host layer to clear its caches.
    case Map.get(context, :clear_caches) do
      nil -> :ok
      clear_fn when is_function(clear_fn) -> clear_fn.()
    end

    # Clear any ETS caches this layer owns.
    Enum.each([:claude_git_root_cache, :claude_session_cache], fn table ->
      if :ets.whereis(table) != :undefined do
        :ets.delete_all_objects(table)
      end
    end)

    :ok
  end

  defp reset_working_directory(context) do
    original_cwd = Map.get(context, :original_cwd)
    if original_cwd, do: File.cd!(original_cwd)
  end

  defp clear_app_state(context, preserved_agent_ids, _preserved_local_agents) do
    case Map.get(context, :set_app_state) do
      nil -> :ok
      set_fn when is_function(set_fn) ->
        set_fn.(fn prev ->
          next_tasks =
            (Map.get(prev, :tasks) || %{})
            |> Enum.reduce(%{}, fn {task_id, task}, acc ->
              if should_kill_task?(task) do
                # Kill running foreground tasks.
                kill_task(task)
                acc
              else
                Map.put(acc, task_id, task)
              end
            end)

          prev
          |> Map.put(:tasks, next_tasks)
          |> Map.put(:preserved_agent_ids, preserved_agent_ids)
          |> Map.put(:file_history, %{snapshots: [], tracked_files: MapSet.new(), snapshot_sequence: 0})
          |> Map.put(:standalone_agent_context, nil)
          |> Map.update(:mcp, %{clients: [], tools: [], commands: [], resources: %{}}, fn mcp ->
            %{clients: [], tools: [], commands: [], resources: %{}, plugin_reconnect_key: Map.get(mcp, :plugin_reconnect_key)}
          end)
        end)
    end
  end

  defp kill_task(task) do
    case Map.get(task, :abort_controller) do
      nil -> :ok
      ctrl when is_pid(ctrl) -> send(ctrl, :abort)
      _ -> :ok
    end

    case Map.get(task, :shell_command) do
      nil -> :ok
      cmd when is_port(cmd) ->
        try do
          Port.close(cmd)
        rescue
          _ -> :ok
        end
      _ -> :ok
    end
  end

  defp clear_session_metadata(context) do
    case Map.get(context, :session_id) do
      nil -> :ok
      session_id ->
        SessionStorage.clear_session_metadata(session_id)
    end
  end

  defp notify_new_session(context, new_session_id) do
    case Map.get(context, :on_new_session) do
      nil -> :ok
      cb when is_function(cb) -> cb.(new_session_id)
    end
  end

  defp run_session_start_hooks(context) do
    case Map.get(context, :run_session_start_hooks) do
      nil -> []
      hook_fn when is_function(hook_fn) ->
        case hook_fn.(:clear) do
          messages when is_list(messages) -> messages
          _ -> []
        end
    end
  end

  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
        e::binary-size(12)>> = hex
      "#{a}-#{b}-#{c}-#{d}-#{e}"
    end)
  end
end
