defmodule ClaudeCode.Task do
  @moduledoc """
  Task types, ID generation, and shared base-state helpers.

  Ported from: src/Task.ts

  Defines the task-type taxonomy, shared status values, and utilities for
  generating stable task IDs. The `TaskStateBase` map shape is used by all
  concrete task implementations (LocalShellTask, LocalAgentTask, etc.) as the
  common base.

  ## Task types

  | Atom                  | TS equivalent            | Meaning                          |
  |-----------------------|--------------------------|----------------------------------|
  | `:local_bash`         | `'local_bash'`           | Shell command (BashTool / cron)  |
  | `:local_agent`        | `'local_agent'`          | Subagent spawned by AgentTool    |
  | `:remote_agent`       | `'remote_agent'`         | Cloud-side remote agent session  |
  | `:in_process_teammate`| `'in_process_teammate'`  | In-process swarm teammate        |
  | `:local_workflow`     | `'local_workflow'`       | WorkflowTool execution           |
  | `:monitor_mcp`        | `'monitor_mcp'`          | MonitorMcpTask long-poll         |
  | `:dream`              | `'dream'`                | Auto-dream memory consolidation  |

  ## Task statuses

  Tasks move through a linear lifecycle: `:pending` → `:running` → terminal.
  Terminal states are `:completed`, `:failed`, and `:killed`.

  ## Task ID format

  IDs consist of a single-character type prefix followed by 8 random
  alphanumeric characters from the case-insensitive alphabet
  `0-9a-z` (36^8 ≈ 2.8 trillion combinations).

  Examples: `"b3f1a9x2k0"` (bash), `"a7c4m1n8p6"` (agent).

  ## Behaviour

  Every concrete task module (LocalShellTask, etc.) implements the
  `ClaudeCode.Task` behaviour, which currently requires a single `kill/2`
  callback. The `call/2` (spawn) and `render/2` callbacks were removed in
  the TypeScript source (`#22546`) and are not included here.
  """

  # ── Constants ─────────────────────────────────────────────────────────────

  @task_id_alphabet String.graphemes("0123456789abcdefghijklmnopqrstuvwxyz")

  @id_prefix_map %{
    local_bash: "b",
    local_agent: "a",
    remote_agent: "r",
    in_process_teammate: "t",
    local_workflow: "w",
    monitor_mcp: "m",
    dream: "d"
  }

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Discriminant for background task categories."
  @type task_type ::
          :local_bash
          | :local_agent
          | :remote_agent
          | :in_process_teammate
          | :local_workflow
          | :monitor_mcp
          | :dream

  @typedoc "Lifecycle status of a background task."
  @type task_status :: :pending | :running | :completed | :failed | :killed

  @typedoc """
  Base state shared by all concrete task implementations.

  Fields mirror `TaskStateBase` in `src/Task.ts`:

  * `id`              – stable task ID string
  * `type`            – task type atom (discriminant)
  * `status`          – lifecycle status atom
  * `description`     – human-readable description shown in the UI
  * `tool_use_id`     – originating tool-use ID, if any
  * `start_time`      – epoch-ms startup timestamp
  * `end_time`        – epoch-ms completion timestamp, or `nil`
  * `total_paused_ms` – cumulative paused-ms (for time-tracking), or `nil`
  * `output_file`     – path to the disk sidecar for streaming output
  * `output_offset`   – byte offset for incremental reads from `output_file`
  * `notified`        – whether the OS notification has been sent
  """
  @type task_state_base :: %{
          id: String.t(),
          type: task_type(),
          status: task_status(),
          description: String.t(),
          tool_use_id: String.t() | nil,
          start_time: integer(),
          end_time: integer() | nil,
          total_paused_ms: integer() | nil,
          output_file: String.t(),
          output_offset: non_neg_integer(),
          notified: boolean()
        }

  @typedoc """
  Input map for spawning a shell task.

  Mirrors `LocalShellSpawnInput` in `src/Task.ts`.
  """
  @type local_shell_spawn_input :: %{
          command: String.t(),
          description: String.t(),
          timeout: non_neg_integer() | nil,
          tool_use_id: String.t() | nil,
          agent_id: String.t() | nil,
          kind: :bash | :monitor | nil
        }

  # ── Behaviour ─────────────────────────────────────────────────────────────

  @doc """
  Callback contract for all task implementations.

  Each concrete task module must implement `kill/2`: given a `task_id` string
  and a `set_app_state` function, it must terminate the running task and
  update app state accordingly.

  The `type/0` and `name/0` callbacks identify the task type and provide a
  human-readable display label.
  """

  @callback name() :: String.t()
  @callback type() :: task_type()
  @callback kill(task_id :: String.t(), set_app_state :: (map() -> map())) :: :ok | {:error, term()}

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns `true` when `status` is a terminal state (no further transitions).

  Mirrors `isTerminalTaskStatus` in `src/Task.ts`.

  ## Examples

      iex> ClaudeCode.Task.terminal_status?(:completed)
      true

      iex> ClaudeCode.Task.terminal_status?(:running)
      false
  """
  @spec terminal_status?(task_status()) :: boolean()
  def terminal_status?(:completed), do: true
  def terminal_status?(:failed), do: true
  def terminal_status?(:killed), do: true
  def terminal_status?(_), do: false

  @doc """
  Generates a new random task ID for the given `type`.

  Format: `<prefix><8 alphanumeric chars>`, e.g. `"b3f1a9x2k0"` for a bash task.
  Falls back to the `"x"` prefix for unknown types.

  ## Examples

      iex> id = ClaudeCode.Task.generate_task_id(:local_bash)
      iex> String.starts_with?(id, "b") and String.length(id) == 9
      true
  """
  @spec generate_task_id(task_type()) :: String.t()
  def generate_task_id(type) do
    prefix = Map.get(@id_prefix_map, type, "x")
    suffix = generate_random_suffix(8)
    prefix <> suffix
  end

  @doc """
  Builds a `task_state_base` map for a new task.

  The `output_file` path is derived from the task ID via
  `ClaudeCode.Utils.Task.DiskOutput.task_output_path/1`.

  Mirrors `createTaskStateBase` in `src/Task.ts`.
  """
  @spec create_task_state_base(
          id :: String.t(),
          type :: task_type(),
          description :: String.t(),
          tool_use_id :: String.t() | nil
        ) :: task_state_base()
  def create_task_state_base(id, type, description, tool_use_id \\ nil) do
    %{
      id: id,
      type: type,
      status: :pending,
      description: description,
      tool_use_id: tool_use_id,
      start_time: System.system_time(:millisecond),
      end_time: nil,
      total_paused_ms: nil,
      output_file: task_output_path(id),
      output_offset: 0,
      notified: false
    }
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  defp generate_random_suffix(length) do
    bytes = :crypto.strong_rand_bytes(length)

    bytes
    |> :binary.bin_to_list()
    |> Enum.map(&Enum.at(@task_id_alphabet, rem(&1, length(@task_id_alphabet))))
    |> Enum.join()
  end

  # Inline default path derivation so Task.ts remains self-contained.
  # The full implementation lives in ClaudeCode.Utils.Task.DiskOutput.
  defp task_output_path(id) do
    dir =
      System.get_env("TMPDIR") ||
        System.get_env("TEMP") ||
        System.get_env("TMP") ||
        "/tmp"

    Path.join([dir, "claude-code-tasks", "#{id}.jsonl"])
  end
end
