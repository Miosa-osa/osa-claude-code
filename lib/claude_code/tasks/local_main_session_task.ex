defmodule ClaudeCode.Tasks.LocalMainSessionTask do
  @moduledoc """
  Handles backgrounding the main session query.

  Ported from: src/tasks/LocalMainSessionTask.ts

  When the user presses Ctrl+B twice during a query the session is
  "backgrounded":

  * The query continues running in the background.
  * The UI clears to a fresh prompt.
  * A `task_notification` is sent when the query completes.

  This reuses `LocalAgentTask` state with `agent_type: "main-session"`.

  ## ID scheme

  Task IDs for main-session tasks use an `"s"` prefix
  (e.g. `"sabcdef01"`) to distinguish them from sub-agent tasks which
  use an `"a"` prefix.
  """

  alias ClaudeCode.Tasks.LocalAgentTask
  alias ClaudeCode.Tasks.TaskManager

  @task_id_alphabet "0123456789abcdefghijklmnopqrstuvwxyz"

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Generate a unique main-session task ID with `"s"` prefix.
  """
  @spec generate_task_id() :: String.t()
  def generate_task_id do
    suffix =
      :crypto.strong_rand_bytes(8)
      |> :binary.bin_to_list()
      |> Enum.map(fn b ->
        String.at(@task_id_alphabet, rem(b, String.length(@task_id_alphabet)))
      end)
      |> Enum.join()

    "s" <> suffix
  end

  @doc """
  Register a backgrounded main-session task.

  Called when the user backgrounds the current session query.  Returns the
  task ID.

  Mirrors `registerMainSessionTask` in `src/tasks/LocalMainSessionTask.ts`.
  """
  @spec register(String.t(), keyword()) :: String.t()
  def register(description, opts \\ []) do
    task_id = generate_task_id()

    :ok =
      LocalAgentTask.register(task_id, description,
        description: description,
        agent_type: "main-session",
        is_backgrounded: true
      )

    if agent_pid = Keyword.get(opts, :agent_pid) do
      TaskManager.update_task(task_id, fn task ->
        %{task | metadata: Map.put(task.metadata, :abort_pid, agent_pid)}
      end)
    end

    task_id
  end

  @doc """
  Complete the main-session task and (if still backgrounded) enqueue a
  notification.

  Mirrors `completeMainSessionTask` in `src/tasks/LocalMainSessionTask.ts`.
  """
  @spec complete(String.t(), boolean()) :: :ok
  def complete(task_id, success) do
    LocalAgentTask.complete(task_id, success)
  end

  @doc """
  Foreground a main-session task — mark it as not-backgrounded so its output
  appears in the main view.  The background query keeps running.

  Mirrors `foregroundMainSessionTask` in `src/tasks/LocalMainSessionTask.ts`.
  """
  @spec foreground(String.t()) :: :ok
  def foreground(task_id) do
    TaskManager.update_task(task_id, fn task ->
      %{task | is_backgrounded: false}
    end)
  end

  @doc """
  Returns `true` when `task` is a main-session task.
  """
  @spec main_session_task?(map()) :: boolean()
  def main_session_task?(%{type: :local_agent, agent_type: "main-session"}), do: true
  def main_session_task?(_), do: false
end
