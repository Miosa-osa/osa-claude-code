defmodule ClaudeCode.Tasks.TaskManager do
  @moduledoc """
  GenServer that tracks all background tasks across their full lifecycle.

  Ported from: src/tasks/ (LocalShellTask, LocalAgentTask, RemoteAgentTask,
  and the shared task framework in src/utils/task/).

  ## Responsibilities

  - Start tasks under `ClaudeCode.Tasks.Supervisor` (a `Task.Supervisor`)
  - Track every task by a stable string ID
  - Expose task status: `:pending`, `:running`, `:completed`, `:failed`, `:stopped`
  - Capture stdout / stderr output as tasks run (ring-buffer, capped at 200 KB)
  - Broadcast output and status changes via `ClaudeCode.PubSub`
  - Provide synchronous reads for status and output (used by `TaskOutputTool`)

  ## Task types

  | Atom | Meaning |
  |------|---------|
  | `:shell` | A shell command run via `System.cmd` |
  | `:agent` | A sub-agent `Task` spawned by `AgentTool` |
  | `:dream` | A named async computation — arbitrary `fun/0` |

  ## PubSub topics

  | Topic | Payload |
  |-------|---------|
  | `"task:output:<id>"` | `{:task_output, id, chunk}` — incremental stdout/stderr |
  | `"task:status:<id>"` | `{:task_status, id, status, task_map}` — status transition |

  ## Usage

      # Create a shell task
      {:ok, id} = ClaudeCode.Tasks.TaskManager.create_task(%{
        type: :shell,
        description: "Run tests",
        command: "mix test"
      })

      # Query status
      {:ok, task} = ClaudeCode.Tasks.TaskManager.get_task(id)

      # Stop it
      :ok = ClaudeCode.Tasks.TaskManager.stop_task(id)

      # List all (active + recently finished)
      tasks = ClaudeCode.Tasks.TaskManager.list_tasks()
  """

  use GenServer

  require Logger

  alias ClaudeCode.Tasks.TaskManager

  @pubsub ClaudeCode.PubSub

  # Keep at most 200 KB of output per task.
  @max_output_bytes 204_800

  # How long completed/failed/stopped tasks stay in the registry before being
  # reaped (5 minutes).
  @reap_after_ms 5 * 60 * 1_000

  # Reap sweep interval.
  @reap_interval_ms 60_000

  # ── Types ─────────────────────────────────────────────────────────────────────

  @type task_status :: :pending | :running | :completed | :failed | :stopped

  @type task_type :: :shell | :agent | :dream

  @type task_entry :: %{
          id: String.t(),
          type: task_type(),
          description: String.t(),
          command: String.t() | nil,
          status: task_status(),
          pid: pid() | nil,
          output: iodata(),
          output_bytes: non_neg_integer(),
          exit_code: integer() | nil,
          error: String.t() | nil,
          started_at: integer() | nil,
          finished_at: integer() | nil,
          # Arbitrary metadata the creator can attach (subject, owner, etc.)
          metadata: map()
        }

  @type create_params :: %{
          required(:type) => task_type(),
          required(:description) => String.t(),
          optional(:command) => String.t(),
          optional(:fun) => (() -> term()),
          optional(:working_directory) => String.t(),
          optional(:timeout_ms) => pos_integer(),
          optional(:metadata) => map()
        }

  # ── Client API ────────────────────────────────────────────────────────────────

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Create and start a new background task.

  Returns `{:ok, task_id}` immediately — the task may still be `:pending`
  until the OTP scheduler actually runs the async process.

  ## Task params

  - `:type` (required) — `:shell | :agent | :dream`
  - `:description` (required) — human-readable label
  - `:command` — shell command string (`:shell` tasks)
  - `:fun` — zero-arity function to execute (`:dream` and `:agent` tasks)
  - `:working_directory` — cwd for shell tasks (defaults to `System.get_env("HOME")`)
  - `:timeout_ms` — hard timeout; task is killed after this many ms
  - `:metadata` — arbitrary map attached to the task entry
  """
  @spec create_task(create_params()) :: {:ok, String.t()} | {:error, String.t()}
  def create_task(params) do
    GenServer.call(__MODULE__, {:create_task, params})
  end

  @doc """
  Return the current snapshot of a task by ID.
  """
  @spec get_task(String.t()) :: {:ok, task_entry()} | {:error, :not_found}
  def get_task(id) do
    GenServer.call(__MODULE__, {:get_task, id})
  end

  @doc """
  Return all tracked tasks, newest first.
  """
  @spec list_tasks() :: [task_entry()]
  def list_tasks do
    GenServer.call(__MODULE__, :list_tasks)
  end

  @doc """
  Update mutable metadata fields of a task (`:description` or `:metadata`).
  Returns `{:error, :not_found}` when no such task exists.
  """
  @spec update_task(String.t(), %{optional(:description) => String.t(), optional(:metadata) => map()}) ::
          :ok | {:error, :not_found}
  def update_task(id, updates) do
    GenServer.call(__MODULE__, {:update_task, id, updates})
  end

  @doc """
  Stop a running task.

  Sends `:brutal_kill` to the underlying `Task` / OS process and transitions
  the task to `:stopped`.  No-op when the task is already terminal.
  """
  @spec stop_task(String.t()) :: :ok | {:error, :not_found}
  def stop_task(id) do
    GenServer.call(__MODULE__, {:stop_task, id})
  end

  @doc """
  Return the accumulated output string for a task.
  """
  @spec get_output(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def get_output(id) do
    case get_task(id) do
      {:ok, task} -> {:ok, IO.iodata_to_binary(task.output)}
      err -> err
    end
  end

  @doc """
  Subscribe to output chunks for `task_id`.
  Messages arrive as `{:task_output, id, chunk}`.
  """
  @spec subscribe_output(String.t()) :: :ok | {:error, term()}
  def subscribe_output(id) do
    Phoenix.PubSub.subscribe(@pubsub, "task:output:#{id}")
  end

  @doc """
  Subscribe to status changes for `task_id`.
  Messages arrive as `{:task_status, id, status, task_entry}`.
  """
  @spec subscribe_status(String.t()) :: :ok | {:error, term()}
  def subscribe_status(id) do
    Phoenix.PubSub.subscribe(@pubsub, "task:status:#{id}")
  end

  # ── GenServer implementation ──────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    Process.send_after(self(), :reap, @reap_interval_ms)
    {:ok, %{tasks: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call({:create_task, params}, _from, state) do
    id = generate_id()

    entry = %{
      id: id,
      type: Map.get(params, :type, :dream),
      description: Map.get(params, :description, ""),
      command: Map.get(params, :command),
      status: :pending,
      pid: nil,
      output: [],
      output_bytes: 0,
      exit_code: nil,
      error: nil,
      started_at: nil,
      finished_at: nil,
      metadata: Map.get(params, :metadata, %{})
    }

    state = put_in(state.tasks[id], entry)

    # Launch asynchronously so the GenServer is not blocked.
    send(self(), {:launch_task, id, params})

    {:reply, {:ok, id}, state}
  end

  @impl true
  def handle_call({:get_task, id}, _from, state) do
    case Map.get(state.tasks, id) do
      nil -> {:reply, {:error, :not_found}, state}
      task -> {:reply, {:ok, task}, state}
    end
  end

  @impl true
  def handle_call(:list_tasks, _from, state) do
    sorted =
      state.tasks
      |> Map.values()
      |> Enum.sort_by(& &1.started_at, {:desc, NilsLast})

    {:reply, sorted, state}
  end

  @impl true
  def handle_call({:update_task, id, updates}, _from, state) do
    case Map.get(state.tasks, id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      task ->
        updated =
          task
          |> maybe_update(:description, updates)
          |> maybe_update(:metadata, updates)

        state = put_in(state.tasks[id], updated)
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_call({:stop_task, id}, _from, state) do
    case Map.get(state.tasks, id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %{status: s} when s in [:completed, :failed, :stopped] ->
        {:reply, :ok, state}

      task ->
        if task.pid && Process.alive?(task.pid) do
          Process.exit(task.pid, :kill)
        end

        state = transition(state, id, :stopped, %{finished_at: monotonic_ms()})
        {:reply, :ok, state}
    end
  end

  # ── Internal messages ─────────────────────────────────────────────────────────

  @impl true
  def handle_info({:launch_task, id, params}, state) do
    case Map.get(state.tasks, id) do
      nil ->
        {:noreply, state}

      task ->
        {task_pid, otp_ref} = spawn_task(id, task.type, params)

        state =
          state
          |> put_in([:tasks, id, :pid], task_pid)
          |> put_in([:tasks, id, :status], :running)
          |> put_in([:tasks, id, :started_at], monotonic_ms())
          |> Map.update!(:monitors, &Map.put(&1, otp_ref, id))

        broadcast_status(id, :running, state.tasks[id])
        {:noreply, state}
    end
  end

  # Output chunk from a running shell task.
  @impl true
  def handle_info({:task_output, id, chunk}, state) do
    case Map.get(state.tasks, id) do
      nil ->
        {:noreply, state}

      task ->
        chunk_bytes = byte_size(chunk)
        new_bytes = task.output_bytes + chunk_bytes

        {output, output_bytes} =
          if new_bytes <= @max_output_bytes do
            {[task.output | chunk], new_bytes}
          else
            # Drop oldest data to stay within the cap.
            tail = binary_part(chunk, max(0, chunk_bytes - (@max_output_bytes - task.output_bytes)), min(chunk_bytes, @max_output_bytes))
            {[tail], byte_size(tail)}
          end

        state = state |> put_in([:tasks, id, :output], output) |> put_in([:tasks, id, :output_bytes], output_bytes)
        Phoenix.PubSub.broadcast(@pubsub, "task:output:#{id}", {:task_output, id, chunk})
        {:noreply, state}
    end
  end

  # Task.Supervisor task completed.
  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    # Demonitor to suppress the subsequent DOWN message.
    Process.demonitor(ref, [:flush])

    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {id, monitors} ->
        state = %{state | monitors: monitors}

        {status, extra} =
          case result do
            {:ok, exit_code} when is_integer(exit_code) ->
              {:completed, %{exit_code: exit_code, finished_at: monotonic_ms()}}

            {:ok, _} ->
              {:completed, %{finished_at: monotonic_ms()}}

            {:error, reason} ->
              {:failed, %{error: inspect(reason), finished_at: monotonic_ms()}}

            _ ->
              {:completed, %{finished_at: monotonic_ms()}}
          end

        state = transition(state, id, status, extra)
        {:noreply, state}
    end
  end

  # Task.Supervisor task crashed.
  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {id, monitors} ->
        state = %{state | monitors: monitors}

        extra =
          case reason do
            :normal -> %{finished_at: monotonic_ms()}
            :killed -> %{error: "Task was killed", finished_at: monotonic_ms()}
            other -> %{error: inspect(other), finished_at: monotonic_ms()}
          end

        status = if reason == :normal, do: :completed, else: :failed
        state = transition(state, id, status, extra)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:reap, state) do
    cutoff = monotonic_ms() - @reap_after_ms
    terminal = [:completed, :failed, :stopped]

    tasks =
      Map.reject(state.tasks, fn {_id, t} ->
        t.status in terminal and t.finished_at != nil and t.finished_at < cutoff
      end)

    Process.send_after(self(), :reap, @reap_interval_ms)
    {:noreply, %{state | tasks: tasks}}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private helpers ───────────────────────────────────────────────────────────

  # Spawn the underlying async work and return {pid, otp_ref}.
  defp spawn_task(id, :shell, params) do
    manager_pid = self()
    cwd = Map.get(params, :working_directory, System.get_env("HOME", "/tmp"))
    command = Map.get(params, :command, "true")
    timeout_ms = Map.get(params, :timeout_ms, :infinity)

    %Task{pid: pid, ref: ref} =
      Task.Supervisor.async_nolink(ClaudeCode.Tasks.Supervisor, fn ->
        run_shell_task(id, command, cwd, timeout_ms, manager_pid)
      end)

    {pid, ref}
  end

  defp spawn_task(id, type, params) when type in [:agent, :dream] do
    fun = Map.get(params, :fun, fn -> :ok end)
    manager_pid = self()

    %Task{pid: pid, ref: ref} =
      Task.Supervisor.async_nolink(ClaudeCode.Tasks.Supervisor, fn ->
        try do
          result = fun.()
          send(manager_pid, {:task_output, id, "Task finished.\n"})
          {:ok, result}
        rescue
          e ->
            msg = Exception.message(e)
            send(manager_pid, {:task_output, id, "[error] #{msg}\n"})
            {:error, msg}
        end
      end)

    {pid, ref}
  end

  # Run a shell command, streaming output back to the manager.
  defp run_shell_task(id, command, cwd, timeout_ms, manager_pid) do
    port =
      Port.open({:spawn, command}, [
        :binary,
        :exit_status,
        {:cd, cwd},
        :stderr_to_stdout,
        {:env, build_env(cwd)}
      ])

    collect_port_output(id, port, timeout_ms, manager_pid)
  end

  defp collect_port_output(id, port, timeout_ms, manager_pid) do
    deadline = if timeout_ms == :infinity, do: :infinity, else: monotonic_ms() + timeout_ms
    do_collect(id, port, deadline, manager_pid)
  end

  defp do_collect(id, port, deadline, manager_pid) do
    remaining =
      cond do
        deadline == :infinity -> :infinity
        true -> max(0, deadline - monotonic_ms())
      end

    receive do
      {^port, {:data, data}} ->
        send(manager_pid, {:task_output, id, data})
        do_collect(id, port, deadline, manager_pid)

      {^port, {:exit_status, code}} ->
        {:ok, code}
    after
      remaining ->
        Port.close(port)
        send(manager_pid, {:task_output, id, "\n[Timed out]\n"})
        {:error, :timeout}
    end
  end

  defp build_env(cwd) do
    System.get_env()
    |> Map.put("PWD", cwd)
    |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
  end

  defp transition(state, id, new_status, extra) do
    case Map.get(state.tasks, id) do
      nil ->
        state

      task ->
        updated = Map.merge(task, Map.put(extra, :status, new_status))
        state = put_in(state.tasks[id], updated)
        broadcast_status(id, new_status, updated)
        state
    end
  end

  defp broadcast_status(id, status, task) do
    Phoenix.PubSub.broadcast(@pubsub, "task:status:#{id}", {:task_status, id, status, task})
  end

  defp maybe_update(task, key, updates) do
    case Map.get(updates, key) do
      nil -> task
      val -> Map.put(task, key, val)
    end
  end

  defp generate_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end

  defp monotonic_ms do
    System.monotonic_time(:millisecond)
  end

  # Custom sorter that puts nils last in descending sort.
  defmodule NilsLast do
    @moduledoc false
    def compare(nil, nil), do: :eq
    def compare(nil, _), do: :gt
    def compare(_, nil), do: :lt
    def compare(a, b), do: if(a >= b, do: :lt, else: :gt)
  end
end
