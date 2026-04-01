defmodule ClaudeCode.Hooks.AgentHooks do
  @moduledoc """
  Agent swarm and teammate management hooks.

  Ports the following TypeScript hooks:
  - useSwarmInitialization.ts — swarm feature init (teammate hooks + context)
  - useTeammateViewAutoExit.ts — auto-exit teammate viewing when agent killed
  - useBackgroundTaskNavigation.ts — Ctrl+arrow navigation through background tasks
  - useLogMessages.ts — transcript logging with compaction awareness
  - useTaskListWatcher.ts — filesystem watcher for tasks-mode task list
  - useTasksV2.ts — TodoV2 task list singleton with file watcher
  - useScheduledTasks.ts — cron/scheduled task REPL integration

  In Elixir:
  - Swarm state is held in `ClaudeCode.State.AppState` (tasks map, team_context)
  - Swarm init is triggered from `ClaudeCode.Session` on startup
  - Teammate view navigation is a pure function over AppState
  - Task list watching uses `:fs` or `FileSystem` library
  - Scheduled tasks use a `GenServer` cron scheduler
  - Transcript logging is handled by `ClaudeCode.Utils.SessionStorage`
  """

  require Logger

  alias ClaudeCode.State.Store

  @pubsub ClaudeCode.PubSub
  @task_debounce_ms 1_000
  @tasks_v2_debounce_ms 50
  @tasks_v2_hide_delay_ms 5_000
  @tasks_v2_fallback_poll_ms 5_000

  # ---------------------------------------------------------------------------
  # useSwarmInitialization — swarm feature init
  # ---------------------------------------------------------------------------

  @doc """
  Initializes swarm features for the session. Handles both fresh spawns
  (from environment variables) and resumed teammate sessions (from transcript).

  Called once on session start when `ENABLE_AGENT_SWARMS` is set.

  Replaces: useSwarmInitialization.ts
  """
  @spec initialize_swarm(
          session_id :: String.t(),
          initial_messages :: [map()] | nil,
          set_app_state_fn :: (map() -> :ok)
        ) :: :ok
  def initialize_swarm(session_id, initial_messages, set_app_state_fn) do
    unless agent_swarms_enabled?() do
      :ok
    else
      Logger.debug("Initializing swarm", session_id: session_id)

      # Try to restore from existing transcript messages first
      if initial_messages && length(initial_messages) > 0 do
        case ClaudeCode.Utils.Swarm.Reconnection.initialize_teammate_context_from_session(
               session_id,
               initial_messages
             ) do
          {:ok, context} ->
            set_app_state_fn.(%{team_context: context})
            :ok

          :not_found ->
            try_init_from_env(session_id, set_app_state_fn)
        end
      else
        try_init_from_env(session_id, set_app_state_fn)
      end
    end
  end

  defp try_init_from_env(session_id, set_app_state_fn) do
    case ClaudeCode.Utils.Teammate.get_dynamic_team_context() do
      nil ->
        :ok

      context ->
        set_app_state_fn.(%{team_context: context})
        ClaudeCode.Utils.Swarm.TeammateInit.initialize_teammate_hooks(session_id)
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # useTeammateViewAutoExit — exit viewing mode on teammate kill/error
  # ---------------------------------------------------------------------------

  @doc """
  Checks whether we should auto-exit teammate view mode.
  Returns `:exit` if the viewed agent was killed or errored, `:stay` otherwise.

  Replaces: useTeammateViewAutoExit.ts
  """
  @spec check_teammate_view_auto_exit(app_state :: map()) :: :exit | :stay
  def check_teammate_view_auto_exit(%{viewing_agent_task_id: nil}), do: :stay

  def check_teammate_view_auto_exit(%{
        viewing_agent_task_id: task_id,
        tasks: tasks
      }) do
    case Map.get(tasks, task_id) do
      nil ->
        # Task evicted — exit view
        :exit

      %{type: :in_process_teammate, status: status, error: error}
      when status in [:killed, :error] or not is_nil(error) ->
        :exit

      _other ->
        :stay
    end
  end

  def check_teammate_view_auto_exit(_), do: :stay

  # ---------------------------------------------------------------------------
  # useBackgroundTaskNavigation — Ctrl+arrow task navigation
  # ---------------------------------------------------------------------------

  @doc """
  Steps the teammate selection by `delta` (+1 forward, -1 backward).
  Returns the updated `viewing_agent_task_id` (nil = leader/hidden).

  Replaces: stepTeammateSelection() from useBackgroundTaskNavigation.ts
  """
  @spec step_teammate_selection(
          app_state :: map(),
          delta :: 1 | -1
        ) :: map()
  def step_teammate_selection(
        %{tasks: tasks, viewing_agent_task_id: current_id} = app_state,
        delta
      ) do
    running = get_running_teammates_sorted(tasks)

    current_pos =
      cond do
        is_nil(current_id) -> :leader
        true -> Enum.find_index(running, &(&1.id == current_id)) || :leader
      end

    new_pos = advance_position(current_pos, delta, length(running))

    new_id =
      case new_pos do
        :leader -> nil
        :hidden -> nil
        idx when is_integer(idx) -> Enum.at(running, idx).id
      end

    Map.put(app_state, :viewing_agent_task_id, new_id)
  end

  defp advance_position(:leader, 1, 0), do: :leader
  defp advance_position(:leader, 1, _n), do: 0
  defp advance_position(:leader, -1, _n), do: :leader
  defp advance_position(idx, 1, n) when idx >= n - 1, do: :leader
  defp advance_position(idx, 1, _n) when is_integer(idx), do: idx + 1
  defp advance_position(0, -1, _n), do: :leader
  defp advance_position(idx, -1, _n) when is_integer(idx), do: idx - 1
  defp advance_position(:hidden, _, _), do: :leader

  defp get_running_teammates_sorted(tasks) do
    tasks
    |> Map.values()
    |> Enum.filter(fn
      %{type: :in_process_teammate, status: s} when s in [:running, :paused] -> true
      _ -> false
    end)
    |> Enum.sort_by(& &1.created_at)
  end

  # ---------------------------------------------------------------------------
  # useLogMessages — transcript logging
  # ---------------------------------------------------------------------------

  @doc """
  Records new messages to the session transcript. Only processes the tail
  since the last recorded length to avoid O(n) rescans.

  Replaces: useLogMessages.ts
  """
  @spec log_new_messages(
          session_id :: String.t(),
          messages :: [map()],
          last_recorded_length :: non_neg_integer()
        ) :: {:ok, new_last_recorded_length :: non_neg_integer()}
  def log_new_messages(session_id, messages, last_recorded_length) do
    new_messages = Enum.drop(messages, last_recorded_length)

    if new_messages == [] do
      {:ok, last_recorded_length}
    else
      ClaudeCode.Utils.SessionStorage.record_transcript(session_id, new_messages)
      {:ok, length(messages)}
    end
  end

  # ---------------------------------------------------------------------------
  # useTaskListWatcher — tasks-mode file watcher
  # ---------------------------------------------------------------------------

  @doc """
  Starts watching the task list directory for the given `task_list_id`.
  Sends `{:task_list_changed, task_list_id}` to `pid` on change.

  Returns `{:ok, watcher_pid}` or `{:error, reason}`.

  Replaces: useTaskListWatcher.ts (fs.watch setup)
  """
  @spec start_task_list_watcher(
          task_list_id :: String.t(),
          pid :: pid()
        ) :: {:ok, pid()} | {:error, term()}
  def start_task_list_watcher(task_list_id, notify_pid) do
    tasks_dir = ClaudeCode.Utils.Tasks.get_tasks_dir(task_list_id)

    case File.mkdir_p(tasks_dir) do
      :ok ->
        debounced_watcher =
          spawn_link(fn ->
            watch_task_list_dir(tasks_dir, task_list_id, notify_pid)
          end)

        {:ok, debounced_watcher}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp watch_task_list_dir(dir, task_list_id, notify_pid) do
    case FileSystem.start_link(dirs: [dir]) do
      {:ok, fs_pid} ->
        FileSystem.subscribe(fs_pid)
        task_list_watcher_loop(task_list_id, notify_pid, nil)

      {:error, reason} ->
        Logger.error("Failed to start file watcher", dir: dir, reason: reason)
    end
  end

  defp task_list_watcher_loop(task_list_id, notify_pid, debounce_ref) do
    receive do
      {:file_event, _watcher_pid, _event} ->
        # Cancel existing debounce timer
        if debounce_ref, do: Process.cancel_timer(debounce_ref)

        new_ref =
          Process.send_after(
            self(),
            :debounce_fire,
            @task_debounce_ms
          )

        task_list_watcher_loop(task_list_id, notify_pid, new_ref)

      :debounce_fire ->
        send(notify_pid, {:task_list_changed, task_list_id})
        task_list_watcher_loop(task_list_id, notify_pid, nil)
    end
  end

  # ---------------------------------------------------------------------------
  # useTasksV2 — TodoV2 task list singleton
  # ---------------------------------------------------------------------------

  @doc """
  Schedules a TasksV2 fallback poll for missed file events.

  Replaces: fallback poll timer in TasksV2Store from useTasksV2.ts
  """
  @spec schedule_tasks_v2_fallback_poll() :: reference()
  def schedule_tasks_v2_fallback_poll do
    Process.send_after(self(), :tasks_v2_fallback_poll, @tasks_v2_fallback_poll_ms)
  end

  @doc """
  Schedules the hide-completed-tasks delay.

  Replaces: hide timer in TasksV2Store from useTasksV2.ts
  """
  @spec schedule_tasks_v2_hide(session_id :: String.t()) :: reference()
  def schedule_tasks_v2_hide(session_id) do
    Process.send_after(self(), {:tasks_v2_hide, session_id}, @tasks_v2_hide_delay_ms)
  end

  @doc """
  Returns true if all tasks in the list are completed.

  Replaces: all-completed check in TasksV2Store from useTasksV2.ts
  """
  @spec all_tasks_completed?(tasks :: [map()]) :: boolean()
  def all_tasks_completed?([]), do: true

  def all_tasks_completed?(tasks) do
    Enum.all?(tasks, &(&1[:status] in [:completed, :done, "completed", "done"]))
  end

  # ---------------------------------------------------------------------------
  # useScheduledTasks — cron scheduler REPL integration
  # ---------------------------------------------------------------------------

  @doc """
  Fires a scheduled task by injecting its prompt into the command queue.

  Replaces: fire callback in useScheduledTasks.ts
  """
  @spec fire_scheduled_task(
          session_id :: String.t(),
          task_name :: String.t(),
          prompt :: String.t()
        ) :: :ok
  def fire_scheduled_task(session_id, task_name, prompt) do
    Logger.debug("Scheduled task firing", session_id: session_id, task: task_name)

    scheduled_message = ClaudeCode.Utils.Messages.create_scheduled_task_fire_message(
      task_name,
      prompt
    )

    ClaudeCode.Utils.MessageQueueManager.enqueue_pending_notification(
      session_id,
      scheduled_message,
      :later
    )

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp agent_swarms_enabled? do
    System.get_env("ENABLE_AGENT_SWARMS") in ["1", "true", "yes"]
  end
end
