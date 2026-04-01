defmodule ClaudeCode.Commands.Agents do
  @moduledoc """
  /agents command — view and manage running sub-agents.

  Ported from: src/commands/agents/agents.tsx

  The TS source renders an `<AgentsMenu>` React component that lists all
  active agent tasks and provides keyboard-driven stop/inspect controls.
  In the Elixir port we expose the same data and actions through a
  structured data API that a TUI layer (or test) can consume.

  ## Returned data

  `call/1` returns `{:ok, %{tasks: [...], permission_context: map()}}` where
  each task entry mirrors the shape stored in `AppState.tasks`.
  """

  alias ClaudeCode.State.Store
  alias ClaudeCode.Tasks.TaskManager

  # ── Types ─────────────────────────────────────────────────────────────────

  @type agent_entry :: %{
          id: String.t(),
          type: atom(),
          status: atom(),
          description: String.t() | nil,
          started_at: non_neg_integer() | nil,
          end_time: non_neg_integer() | nil
        }

  @type result :: %{
          agents: [agent_entry()],
          permission_context: map()
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Return the list of active agents together with the current permission
  context so a caller can decide which actions are available.
  """
  @spec call() :: {:ok, result()}
  def call do
    app_state = Store.get()

    tasks =
      app_state.tasks
      |> Map.values()
      |> Enum.filter(&agent_task?/1)
      |> Enum.sort_by(& &1[:started_at], :desc)

    agents = Enum.map(tasks, &to_agent_entry/1)

    {:ok,
     %{
       agents: agents,
       permission_context: app_state.tool_permission_context
     }}
  end

  @doc """
  Stop a specific agent by its task ID.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec stop_agent(String.t()) :: :ok | {:error, String.t()}
  def stop_agent(task_id) when is_binary(task_id) do
    case TaskManager.stop_task(task_id) do
      :ok -> :ok
      {:error, :not_found} -> {:error, "Agent #{task_id} not found"}
      {:error, reason} -> {:error, "Failed to stop agent: #{inspect(reason)}"}
    end
  end

  @doc """
  Return detailed information for a single agent.
  """
  @spec get_agent(String.t()) :: {:ok, agent_entry()} | {:error, :not_found}
  def get_agent(task_id) do
    case TaskManager.get_task(task_id) do
      {:ok, task} -> {:ok, to_agent_entry(task)}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp agent_task?(task) do
    task[:type] in [:agent, :remote_agent, :ultraplan] and
      task[:status] in [:pending, :running]
  end

  defp to_agent_entry(task) do
    %{
      id: task[:id] || "",
      type: task[:type] || :agent,
      status: task[:status] || :unknown,
      description: task[:description] || task[:command],
      started_at: task[:started_at],
      end_time: task[:end_time]
    }
  end
end
