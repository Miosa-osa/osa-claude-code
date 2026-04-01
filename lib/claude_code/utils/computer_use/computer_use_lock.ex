defmodule ClaudeCode.Utils.ComputerUse.ComputerUseLock do
  @moduledoc """
  File-based mutual-exclusion lock for the computer-use MCP session.

  Ported from: src/utils/computerUse/computerUseLock.ts

  ## Contract

  Only one Claude Code session at a time may exercise computer-use tools.
  The lock is a JSON file at `~/.claude/computer-use.lock` containing:

      {"session_id": "<uuid>", "pid": 12345, "acquired_at": 1700000000000}

  Lock acquisition uses `File.open` with the `:exclusive` flag (O_EXCL
  equivalent) — at most one process sees the create succeed.

  ## Stale lock recovery

  If the file exists but the owning PID is no longer running (signal 0 probe),
  the lock is treated as stale and unlinked before retrying acquisition.

  ## Process-local tracking

  `is_lock_held_locally?/0` returns `true` when THIS process successfully
  acquired the lock and hasn't released it yet. This is used to skip the disk
  check on non-CU turns.

  ## API

    * `try_acquire/1`          — attempt to acquire the lock
    * `release/0`              — release the lock (idempotent)
    * `check/0`                — check lock state without acquiring
    * `is_lock_held_locally?/0` — zero-cost in-process check
  """

  require Logger

  @lock_filename "computer-use.lock"

  # Process dictionary key for the locally held state
  @held_key :cu_lock_held

  @type acquire_result ::
          {:acquired, fresh: boolean()}
          | {:blocked, by: String.t()}

  @type check_result ::
          :free
          | :held_by_self
          | {:blocked, by: String.t()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Attempt to acquire the computer-use lock.

  Returns `{:acquired, fresh: true}` on a fresh acquisition (first tool call
  of a CU turn — callers fire enter-notifications here).
  Returns `{:acquired, fresh: false}` when the current session already holds the lock.
  Returns `{:blocked, by: session_id}` when another live session holds it.
  """
  @spec try_acquire(String.t()) :: acquire_result()
  def try_acquire(session_id) do
    File.mkdir_p!(config_home())

    lock = %{"session_id" => session_id, "pid" => os_pid(), "acquired_at" => now_ms()}

    if try_create_exclusive(lock) do
      register_local()
      {:acquired, fresh: true}
    else
      handle_existing_lock(lock, session_id)
    end
  end

  @doc """
  Release the lock if the current session owns it.

  Returns `true` when the lock file was actually removed (callers fire
  exit-notifications here). Subsequent calls return `false` (idempotent).
  """
  @spec release(String.t()) :: boolean()
  def release(session_id) do
    clear_local()

    case read_lock() do
      {:ok, %{"session_id" => ^session_id}} ->
        case File.rm(lock_path()) do
          :ok ->
            Logger.debug("[ComputerUseLock] Released lock")
            true

          _ ->
            false
        end

      _ ->
        false
    end
  end

  @doc """
  Check lock state without acquiring.

  Does stale-PID recovery (unlinks) so a dead session's lock doesn't block
  `request_access`.
  """
  @spec check(String.t()) :: check_result()
  def check(session_id) do
    case read_lock() do
      {:error, _} ->
        :free

      {:ok, %{"session_id" => ^session_id}} ->
        :held_by_self

      {:ok, %{"session_id" => other_session, "pid" => pid}} ->
        if process_running?(pid) do
          {:blocked, by: other_session}
        else
          Logger.debug("[ComputerUseLock] Recovering stale lock from session #{other_session} (PID #{pid})")
          File.rm(lock_path())
          :free
        end

      _ ->
        :free
    end
  end

  @doc """
  Zero-cost check: does THIS process hold the lock right now?
  """
  @spec is_lock_held_locally?() :: boolean()
  def is_lock_held_locally? do
    Process.get(@held_key) == true
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp handle_existing_lock(lock, session_id) do
    case read_lock() do
      {:error, _} ->
        # Corrupt / unparseable — treat as stale
        File.rm(lock_path())

        if try_create_exclusive(lock) do
          register_local()
          {:acquired, fresh: true}
        else
          blocked_by = read_lock_session_id()
          {:blocked, by: blocked_by}
        end

      {:ok, %{"session_id" => ^session_id}} ->
        # Re-entrant
        {:acquired, fresh: false}

      {:ok, %{"session_id" => other, "pid" => pid}} ->
        if process_running?(pid) do
          {:blocked, by: other}
        else
          # Stale — recover
          Logger.debug("[ComputerUseLock] Recovering stale lock from session #{other} (PID #{pid})")
          File.rm(lock_path())

          if try_create_exclusive(lock) do
            register_local()
            {:acquired, fresh: true}
          else
            {:blocked, by: read_lock_session_id()}
          end
        end
    end
  end

  defp try_create_exclusive(lock) do
    json = Jason.encode!(lock)
    path = lock_path()

    case File.open(path, [:write, :exclusive]) do
      {:ok, file} ->
        IO.write(file, json)
        File.close(file)
        true

      {:error, :eexist} ->
        false

      {:error, reason} ->
        Logger.warning("[ComputerUseLock] exclusive create failed: #{inspect(reason)}")
        false
    end
  end

  defp read_lock do
    case File.read(lock_path()) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> {:error, :invalid}
        end

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_lock_session_id do
    case read_lock() do
      {:ok, %{"session_id" => id}} -> id
      _ -> "unknown"
    end
  end

  defp process_running?(pid) when is_integer(pid) do
    # Signal 0 probe — checks if the process exists without sending a signal
    case :os.type() do
      {:unix, _} ->
        case System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true) do
          {_, 0} -> true
          _ -> false
        end

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp register_local, do: Process.put(@held_key, true)
  defp clear_local, do: Process.delete(@held_key)

  defp lock_path, do: Path.join(config_home(), @lock_filename)

  defp config_home do
    System.get_env("CLAUDE_CONFIG_HOME") ||
      System.get_env("CLAUDE_CONFIG_DIR") ||
      Path.join(System.user_home!(), ".claude")
  end

  defp now_ms, do: System.os_time(:millisecond)

  defp os_pid, do: System.pid() |> String.to_integer()
end
