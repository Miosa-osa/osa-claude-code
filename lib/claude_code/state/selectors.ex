defmodule ClaudeCode.State.Selectors do
  @moduledoc """
  Pure derived-state selectors for `AppState`.

  Keep selectors pure — data extraction only, no side effects.

  Ported from: src/state/selectors.ts
  """

  alias ClaudeCode.State.AppState

  # ── Types ──────────────────────────────────────────────────────────────

  @typedoc """
  Discriminated union describing where user input should be routed.

  - `{:leader, nil}` — input goes to the leader (main) agent.
  - `{:viewed, task}` — input goes to the in-process teammate currently in view.
  - `{:named_agent, task}` — input goes to a named local agent currently in view.
  """
  @type active_agent_for_input ::
          {:leader, nil}
          | {:viewed, map()}
          | {:named_agent, map()}

  # ── Selectors ──────────────────────────────────────────────────────────

  @doc """
  Returns the in-process teammate task currently being viewed, or `nil`.

  Returns `nil` when:
  - No teammate is being viewed (`viewing_agent_task_id` is `nil`)
  - The task ID does not exist in `tasks`
  - The task is not an in-process teammate task (`type != "in_process_teammate"`)
  """
  @spec get_viewed_teammate_task(AppState.t() | map()) :: map() | nil
  def get_viewed_teammate_task(%{viewing_agent_task_id: nil}), do: nil

  def get_viewed_teammate_task(%{viewing_agent_task_id: task_id, tasks: tasks}) do
    case Map.get(tasks, task_id) do
      %{type: "in_process_teammate"} = task -> task
      _ -> nil
    end
  end

  @doc """
  Determines where user input should be routed.

  Returns:
  - `{:leader, nil}` — not viewing any agent; input goes to the leader.
  - `{:viewed, task}` — viewing an in-process teammate; input goes to that agent.
  - `{:named_agent, task}` — viewing a local named agent; input goes to that agent.
  """
  @spec get_active_agent_for_input(AppState.t() | map()) :: active_agent_for_input()
  def get_active_agent_for_input(app_state) do
    case get_viewed_teammate_task(app_state) do
      %{} = task ->
        {:viewed, task}

      nil ->
        case app_state do
          %{viewing_agent_task_id: task_id, tasks: tasks} when not is_nil(task_id) ->
            case Map.get(tasks, task_id) do
              %{type: "local_agent"} = task -> {:named_agent, task}
              _ -> {:leader, nil}
            end

          _ ->
            {:leader, nil}
        end
    end
  end
end
