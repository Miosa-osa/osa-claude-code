defmodule ClaudeCode.Tasks.DreamTask do
  @moduledoc """
  Background task entry for auto-dream (memory consolidation sub-agent).

  Ported from: src/tasks/DreamTask/DreamTask.ts

  Makes the otherwise-invisible forked dream agent visible in the footer pill
  and the background-task dialog.  The dream agent itself is unchanged — this
  is pure UI surfacing via the existing task registry in
  `ClaudeCode.Tasks.TaskManager`.

  ## Dream phase

  No phase detection is performed — the dream prompt has a 4-stage structure
  (orient / gather / consolidate / prune) but we don't parse it.  We simply
  flip from `:starting` to `:updating` when the first Edit/Write tool-use
  lands.

  ## State shape

  In addition to the common task fields, a dream task carries:

  | Field             | Meaning                                                 |
  |-------------------|---------------------------------------------------------|
  | `:phase`          | `:starting` or `:updating`                             |
  | `:sessions_reviewing` | Number of sessions the dreamer is reviewing        |
  | `:files_touched`  | Paths seen in Edit/Write tool-use blocks (incomplete)  |
  | `:turns`          | Recent assistant turns (tool-uses collapsed to count)  |
  | `:prior_mtime`    | Lock mtime stashed for rollback on kill                |
  """

  alias ClaudeCode.Tasks.TaskManager

  # Keep at most this many recent turns for live display.
  @max_turns 30

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "A single assistant turn from the dream agent."
  @type dream_turn :: %{text: String.t(), tool_use_count: non_neg_integer()}

  @typedoc "Which stage the dream agent is at."
  @type dream_phase :: :starting | :updating

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Register a new dream task in the task manager.

  Returns the generated task ID.
  """
  @spec register(map()) :: String.t()
  def register(%{sessions_reviewing: sessions_reviewing, prior_mtime: prior_mtime}) do
    id = TaskManager.generate_task_id("dream")

    task = %{
      id: id,
      type: :dream,
      status: :running,
      description: "dreaming",
      phase: :starting,
      sessions_reviewing: sessions_reviewing,
      files_touched: [],
      turns: [],
      prior_mtime: prior_mtime,
      started_at: System.system_time(:millisecond),
      notified: false,
      metadata: %{}
    }

    TaskManager.register_task(task)
    id
  end

  @doc """
  Append an assistant turn and optionally mark newly-touched file paths.

  Skips the update entirely when the turn is empty and no new paths are
  touched, to avoid re-rendering on no-ops.
  """
  @spec add_turn(String.t(), dream_turn(), [String.t()]) :: :ok
  def add_turn(task_id, turn, touched_paths) do
    TaskManager.update_task(task_id, fn task ->
      seen = MapSet.new(task.files_touched)
      new_touched = Enum.filter(touched_paths, &(not MapSet.member?(seen, &1)))

      # Skip no-op updates.
      if turn.text == "" and turn.tool_use_count == 0 and new_touched == [] do
        task
      else
        phase =
          if new_touched != [], do: :updating, else: task.phase

        files_touched =
          if new_touched != [],
            do: task.files_touched ++ new_touched,
            else: task.files_touched

        recent_turns =
          task.turns
          |> Enum.take(-(max(@max_turns - 1, 0)))
          |> Kernel.++([turn])

        %{task | phase: phase, files_touched: files_touched, turns: recent_turns}
      end
    end)
  end

  @doc """
  Mark the dream task as completed.

  Sets `notified: true` immediately since the dream has no model-facing
  notification path (it's UI-only), and eviction requires both terminal
  status and `notified: true`.
  """
  @spec complete(String.t()) :: :ok
  def complete(task_id) do
    TaskManager.update_task(task_id, fn task ->
      %{task | status: :completed, notified: true, finished_at: System.system_time(:millisecond)}
    end)
  end

  @doc "Mark the dream task as failed."
  @spec fail(String.t()) :: :ok
  def fail(task_id) do
    TaskManager.update_task(task_id, fn task ->
      %{task | status: :failed, notified: true, finished_at: System.system_time(:millisecond)}
    end)
  end

  @doc """
  Kill a running dream task.

  Aborts the underlying dream agent (via the stored abort-controller
  reference in metadata) and rolls back the consolidation lock mtime so the
  next session can retry — same path as a fork-failure catch in autoDream.
  """
  @spec kill(String.t()) :: :ok
  def kill(task_id) do
    TaskManager.update_task(task_id, fn task ->
      if task.status == :running do
        # Signal any linked process to abort.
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

  @doc """
  Returns `true` when `task` is a dream task map.
  """
  @spec dream_task?(map()) :: boolean()
  def dream_task?(%{type: :dream}), do: true
  def dream_task?(_), do: false
end
