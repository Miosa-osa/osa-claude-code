defmodule ClaudeCode.Utils.Lockfile do
  @moduledoc """
  File locking utilities for preventing concurrent access.

  Ported from: src/utils/lockfile.ts

  ## Overview

  Provides simple advisory file locking using lock files.  In Elixir this is
  implemented using atomic file creation (`:exclusive` flag) which behaves
  like `O_CREAT | O_EXCL` — the operation fails if the file already exists.

  ## Key Functions

    * `lock/2` — Acquires an exclusive lock on `file`, returning a release function.
    * `unlock/1` — Releases an existing lock.
    * `check/1` — Returns true when `file` is currently locked.
    * `with_lock/3` — Acquires a lock, runs a function, then releases it.
  """

  @default_retry_ms 50
  @default_timeout_ms 5_000

  @doc """
  Acquires an exclusive lock on `file`.

  The lock file is `file <> ".lock"`.

  Returns `{:ok, release_fn}` where `release_fn` is a zero-arity function
  that removes the lock file when called.

  Returns `{:error, :locked}` when the lock is already held and the timeout
  expires.

  ## Options

    * `:timeout_ms` — Maximum wait time in ms (default #{@default_timeout_ms}).
    * `:retry_ms` — Polling interval in ms (default #{@default_retry_ms}).
  """
  @spec lock(String.t(), keyword()) :: {:ok, (() -> :ok)} | {:error, :locked}
  def lock(file, opts \\ []) when is_binary(file) do
    lock_path = lock_file_path(file)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    retry_ms = Keyword.get(opts, :retry_ms, @default_retry_ms)

    deadline = System.monotonic_time(:millisecond) + timeout

    do_lock(lock_path, deadline, retry_ms)
  end

  @doc """
  Releases the lock on `file` by removing its lock file.

  Returns `:ok` whether or not the lock file exists.
  """
  @spec unlock(String.t()) :: :ok
  def unlock(file) when is_binary(file) do
    lock_path = lock_file_path(file)
    File.rm(lock_path)
    :ok
  end

  @doc """
  Returns true when `file` is currently locked.
  """
  @spec check(String.t()) :: boolean()
  def check(file) when is_binary(file) do
    File.exists?(lock_file_path(file))
  end

  @doc """
  Acquires a lock on `file`, runs `fun`, and releases the lock.

  Returns `{:ok, result}` on success or `{:error, reason}` when the lock
  cannot be acquired.
  """
  @spec with_lock(String.t(), (() -> result), keyword()) :: {:ok, result} | {:error, term()}
        when result: term()
  def with_lock(file, fun, opts \\ []) when is_binary(file) and is_function(fun, 0) do
    case lock(file, opts) do
      {:ok, release} ->
        try do
          result = fun.()
          {:ok, result}
        after
          release.()
        end

      {:error, _} = error ->
        error
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec lock_file_path(String.t()) :: String.t()
  defp lock_file_path(file), do: file <> ".lock"

  @spec do_lock(String.t(), integer(), pos_integer()) :: {:ok, (() -> :ok)} | {:error, :locked}
  defp do_lock(lock_path, deadline, retry_ms) do
    # Create lock dir if needed
    lock_dir = Path.dirname(lock_path)

    unless File.dir?(lock_dir) do
      File.mkdir_p!(lock_dir)
    end

    # Attempt atomic exclusive create
    case File.open(lock_path, [:write, :exclusive]) do
      {:ok, fd} ->
        File.close(fd)
        release_fn = fn ->
          File.rm(lock_path)
          :ok
        end

        {:ok, release_fn}

      {:error, _} ->
        # Lock file exists — check timeout and retry
        now = System.monotonic_time(:millisecond)

        if now >= deadline do
          {:error, :locked}
        else
          Process.sleep(retry_ms)
          do_lock(lock_path, deadline, retry_ms)
        end
    end
  end
end
