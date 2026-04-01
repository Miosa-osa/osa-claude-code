defmodule ClaudeCode.Utils.Sleep do
  @moduledoc """
  Abort-responsive sleep and timeout race helpers.

  Ported from: src/utils/sleep.ts

  ## Overview

  Provides `sleep/2` for interruptible delays and `with_timeout/3` for
  racing a task against a deadline.

  In Elixir, "abort signals" are modelled as a flag in the process dictionary
  or as a message from a supervisor.  The simplest approach is to pass a
  `reference` that can be cancelled via `send/2`, which is checked at the
  sleep site.

  ## Usage

      # Plain sleep
      ClaudeCode.Utils.Sleep.sleep(1_000)

      # Sleep that resolves early when `cancel_ref` is sent a message
      cancel_ref = make_ref()
      spawn(fn -> ClaudeCode.Utils.Sleep.sleep(5_000, cancel_ref) end)
      send(self(), {:cancel, cancel_ref})
  """

  @doc """
  Sleeps for `ms` milliseconds.

  If `cancel_ref` is provided, the calling process will wake immediately
  when it receives `{:cancel, cancel_ref}`.  Otherwise it sleeps the full
  duration.

  ## Options

    * `:throw_on_abort` — When `true`, raises `ClaudeCode.Utils.Errors.AbortError`
      on cancellation instead of returning `:ok`.

  Returns `:ok` or raises `AbortError` depending on options.
  """
  @spec sleep(non_neg_integer(), reference() | nil, keyword()) :: :ok
  def sleep(ms, cancel_ref \\ nil, opts \\ [])

  def sleep(0, _cancel_ref, _opts), do: :ok

  def sleep(ms, nil, _opts) when is_integer(ms) and ms > 0 do
    Process.sleep(ms)
  end

  def sleep(ms, cancel_ref, opts) when is_integer(ms) and ms > 0 and is_reference(cancel_ref) do
    throw_on_abort = Keyword.get(opts, :throw_on_abort, false)

    receive do
      {:cancel, ^cancel_ref} ->
        if throw_on_abort do
          raise ClaudeCode.Utils.Errors.AbortError, message: "Operation aborted"
        else
          :ok
        end
    after
      ms -> :ok
    end
  end

  @doc """
  Runs `fun` in a task and races it against a `ms`-millisecond timeout.

  Returns `{:ok, result}` when `fun` completes in time, or
  `{:error, :timeout}` when the deadline is exceeded.

  The underlying task continues running even after a timeout — this only
  returns control to the caller.  If you need to cancel the underlying work,
  pass an abort mechanism directly to `fun`.

  ## Examples

      iex> ClaudeCode.Utils.Sleep.with_timeout(fn -> 42 end, 1_000, "timed out")
      {:ok, 42}

      iex> ClaudeCode.Utils.Sleep.with_timeout(fn -> Process.sleep(10_000) end, 10, "timed out")
      {:error, "timed out"}
  """
  @spec with_timeout((-> result), pos_integer(), String.t()) ::
          {:ok, result} | {:error, String.t()}
        when result: term()
  def with_timeout(fun, ms, message) when is_function(fun, 0) and is_integer(ms) and ms > 0 do
    task = Task.async(fun)

    case Task.yield(task, ms) do
      {:ok, result} ->
        {:ok, result}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, message}
    end
  end

  @doc """
  Like `with_timeout/3` but raises `RuntimeError` on timeout.
  """
  @spec with_timeout!(( -> result), pos_integer(), String.t()) :: result when result: term()
  def with_timeout!(fun, ms, message) do
    case with_timeout(fun, ms, message) do
      {:ok, result} -> result
      {:error, msg} -> raise msg
    end
  end
end
