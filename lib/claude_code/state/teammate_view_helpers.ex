defmodule ClaudeCode.State.TeammateViewHelpers do
  @moduledoc """
  UI helpers for entering and exiting the teammate transcript view.

  These functions operate as pure `AppState` updaters — they take
  `set_app_state` callback and transform state atomically, logging the
  appropriate analytics events.

  Ported from: src/state/teammateViewHelpers.ts
  """

  alias ClaudeCode.State.AppState
  require Logger

  # Grace period after a terminal task before the panel is evicted from the
  # task list.  Kept in sync with `PANEL_GRACE_MS` in framework.ts.
  @panel_grace_ms 30_000

  @type set_app_state :: (( AppState.t() -> AppState.t()) -> :ok)

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Transitions the UI to view a teammate's transcript.

  - Sets `viewing_agent_task_id` to `task_id`.
  - For `local_agent` tasks: sets `retain: true` (blocks eviction, enables
    stream-append, triggers disk bootstrap) and clears `evict_after`.
  - If switching away from another agent, releases the previous one back to
    stub form.
  """
  @spec enter_teammate_view(String.t(), set_app_state()) :: :ok
  def enter_teammate_view(task_id, set_app_state) do
    log_event("tengu_transcript_view_enter")

    set_app_state.(fn prev ->
      task = Map.get(prev.tasks, task_id)
      prev_id = prev.viewing_agent_task_id
      prev_task = if prev_id != nil, do: Map.get(prev.tasks, prev_id), else: nil

      switching =
        prev_id != nil and
          prev_id != task_id and
          is_local_agent?(prev_task) and
          Map.get(prev_task, :retain, false)

      needs_retain =
        is_local_agent?(task) and
          (not Map.get(task, :retain, false) or Map.get(task, :evict_after) != nil)

      needs_view =
        prev.viewing_agent_task_id != task_id or
          prev.view_selection_mode != "viewing-agent"

      if not needs_retain and not needs_view and not switching do
        prev
      else
        tasks =
          if switching or needs_retain do
            tasks = prev.tasks

            tasks =
              if switching do
                Map.put(tasks, prev_id, release(prev_task))
              else
                tasks
              end

            tasks =
              if needs_retain do
                updated = task |> Map.put(:retain, true) |> Map.put(:evict_after, nil)
                Map.put(tasks, task_id, updated)
              else
                tasks
              end

            tasks
          else
            prev.tasks
          end

        %{prev | viewing_agent_task_id: task_id, view_selection_mode: "viewing-agent", tasks: tasks}
      end
    end)
  end

  @doc """
  Exit teammate transcript view and return to the leader's view.

  Drops `retain` and clears messages back to stub form. If the task has
  reached a terminal status, schedules eviction via `evict_after` so the
  row lingers briefly before disappearing.
  """
  @spec exit_teammate_view(set_app_state()) :: :ok
  def exit_teammate_view(set_app_state) do
    log_event("tengu_transcript_view_exit")

    set_app_state.(fn prev ->
      id = prev.viewing_agent_task_id

      cleared = %{prev | viewing_agent_task_id: nil, view_selection_mode: "none"}

      cond do
        id == nil ->
          if prev.view_selection_mode == "none", do: prev, else: cleared

        true ->
          task = Map.get(prev.tasks, id)

          if not is_local_agent?(task) or not Map.get(task, :retain, false) do
            cleared
          else
            %{cleared | tasks: Map.put(prev.tasks, id, release(task))}
          end
      end
    end)
  end

  @doc """
  Context-sensitive stop/dismiss.

  - If the task is running: aborts it (calls `abort_controller.abort()`).
  - If the task is terminal: dismisses it by setting `evict_after: 0` so it
    is immediately hidden.  If the dismissed task is currently being viewed,
    also exits to the leader.
  """
  @spec stop_or_dismiss_agent(String.t(), set_app_state()) :: :ok
  def stop_or_dismiss_agent(task_id, set_app_state) do
    set_app_state.(fn prev ->
      task = Map.get(prev.tasks, task_id)

      if not is_local_agent?(task) do
        prev
      else
        cond do
          Map.get(task, :status) == "running" ->
            # Signal abort — the actual abort is handled by whoever holds the
            # abort_controller reference.
            abort_task(task)
            prev

          Map.get(task, :evict_after) == 0 ->
            prev

          true ->
            viewing_this = prev.viewing_agent_task_id == task_id
            dismissed = release(task) |> Map.put(:evict_after, 0)

            base = %{prev | tasks: Map.put(prev.tasks, task_id, dismissed)}

            if viewing_this do
              %{base | viewing_agent_task_id: nil, view_selection_mode: "none"}
            else
              base
            end
        end
      end
    end)
  end

  # ── Private helpers ─────────────────────────────────────────────────────

  # Returns the task released back to stub form:
  # - retain: false
  # - messages: nil (cleared)
  # - disk_loaded: false
  # - evict_after: set if status is terminal
  defp release(task) do
    evict_after =
      if terminal_task_status?(Map.get(task, :status)) do
        System.monotonic_time(:millisecond) + @panel_grace_ms
      else
        nil
      end

    task
    |> Map.put(:retain, false)
    |> Map.put(:messages, nil)
    |> Map.put(:disk_loaded, false)
    |> Map.put(:evict_after, evict_after)
  end

  defp is_local_agent?(nil), do: false

  defp is_local_agent?(task) do
    is_map(task) and Map.get(task, :type) == "local_agent"
  end

  defp terminal_task_status?(status) when status in ["done", "error", "aborted"], do: true
  defp terminal_task_status?(_), do: false

  defp abort_task(task) do
    case Map.get(task, :abort_controller) do
      pid when is_pid(pid) -> send(pid, :abort)
      fun when is_function(fun, 0) -> fun.()
      _ -> :noop
    end
  end

  defp log_event(event) do
    Logger.debug("[TeammateViewHelpers] event=#{event}")

    case :erlang.function_exported(ClaudeCode.Analytics, :log_event, 2) do
      true -> apply(ClaudeCode.Analytics, :log_event, [event, %{}])
      false -> :noop
    end
  end
end
