defmodule ClaudeCode.Tasks.InProcessTeammateTask do
  @moduledoc """
  Task state and helpers for in-process teammate tasks.

  Ported from: src/tasks/InProcessTeammateTask/types.ts and
               src/tasks/InProcessTeammateTask/InProcessTeammateTask.tsx

  An in-process teammate is a sub-agent that runs inside the same BEAM node as
  the leader.  It differs from a `LocalAgentTask` in that the teammate can
  exchange mailbox messages with the leader, has its own permission mode, and
  can be cycled into foreground view independently.

  ## State shape (in addition to common task fields)

  | Field                       | Meaning                                                      |
  |-----------------------------|--------------------------------------------------------------|
  | `:identity`                 | `TeammateIdentity` — agent_id, agent_name, team_name, etc.  |
  | `:prompt`                   | Initial prompt sent to the teammate                         |
  | `:model`                    | Optional model override                                     |
  | `:awaiting_plan_approval`   | Whether the teammate is waiting for plan approval           |
  | `:permission_mode`          | Permission mode for this teammate                           |
  | `:is_idle`                  | Whether the teammate is currently idle                      |
  | `:shutdown_requested`       | Whether shutdown has been requested                         |
  | `:pending_user_messages`    | Queue of messages to deliver when viewing transcript        |
  | `:last_reported_tool_count` | For computing deltas in notifications                       |
  | `:last_reported_token_count`| For computing deltas in notifications                       |

  ## UI message cap

  The `:messages` list is capped at `@teammate_messages_ui_cap` to bound
  AppState memory.  The full conversation lives in the local allMessages array
  and on disk at the agent transcript path.
  """

  alias ClaudeCode.Tasks.TaskManager

  # Cap on messages kept in task.messages (the UI mirror).
  @teammate_messages_ui_cap 50

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc """
  Identity of a teammate — stored as plain data in AppState, NOT a reference
  to AsyncLocalStorage.
  """
  @type teammate_identity :: %{
          agent_id: String.t(),
          agent_name: String.t(),
          team_name: String.t(),
          color: String.t() | nil,
          plan_mode_required: boolean(),
          parent_session_id: String.t()
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc "Returns the UI message cap constant."
  @spec teammate_messages_ui_cap() :: pos_integer()
  def teammate_messages_ui_cap, do: @teammate_messages_ui_cap

  @doc """
  Append `item` to `prev` (a list or `nil`), capping the result at
  `@teammate_messages_ui_cap` by dropping the oldest entries.

  Always returns a new list (immutability).

  Mirrors `appendCappedMessage` in `src/tasks/InProcessTeammateTask/types.ts`.
  """
  @spec append_capped_message([term()] | nil, term()) :: [term()]
  def append_capped_message(nil, item), do: [item]
  def append_capped_message([], item), do: [item]

  def append_capped_message(prev, item) when length(prev) >= @teammate_messages_ui_cap do
    tail = Enum.drop(prev, length(prev) - (@teammate_messages_ui_cap - 1))
    tail ++ [item]
  end

  def append_capped_message(prev, item), do: prev ++ [item]

  @doc """
  Returns `true` when `task` is an in-process teammate task map.
  """
  @spec in_process_teammate_task?(map()) :: boolean()
  def in_process_teammate_task?(%{type: :in_process_teammate}), do: true
  def in_process_teammate_task?(_), do: false

  @doc """
  Register a new in-process teammate task.

  Returns the generated task ID.
  """
  @spec register(teammate_identity(), String.t(), keyword()) :: String.t()
  def register(identity, prompt, opts \\ []) do
    id = identity.agent_id

    task = %{
      id: id,
      type: :in_process_teammate,
      status: :running,
      description: "teammate #{identity.agent_name}@#{identity.team_name}",
      identity: identity,
      prompt: prompt,
      model: Keyword.get(opts, :model),
      awaiting_plan_approval: false,
      permission_mode: Keyword.get(opts, :permission_mode, :default),
      is_idle: false,
      shutdown_requested: false,
      pending_user_messages: [],
      messages: [],
      last_reported_tool_count: 0,
      last_reported_token_count: 0,
      started_at: System.system_time(:millisecond),
      notified: false,
      metadata: %{}
    }

    TaskManager.register_task(task)
    id
  end

  @doc """
  Kill a running teammate task.
  """
  @spec kill(String.t()) :: :ok
  def kill(task_id) do
    TaskManager.update_task(task_id, fn task ->
      if task.status == :running do
        if pid = get_in(task, [:metadata, :abort_pid]) do
          send(pid, :abort)
        end

        %{
          task
          | status: :killed,
            notified: true,
            finished_at: System.system_time(:millisecond)
        }
      else
        task
      end
    end)
  end
end
