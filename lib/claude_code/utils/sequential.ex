defmodule ClaudeCode.Utils.Sequential do
  @moduledoc """
  Sequential execution wrapper to prevent race conditions.

  Ported from: src/utils/sequential.ts

  ## Overview

  Ensures that concurrent calls to a wrapped function are executed one at a
  time in the order they were received.

  In Elixir/OTP, sequential execution is idiomatically achieved via a
  `GenServer`.  This module provides a lightweight `Agent`-backed wrapper as
  a close analogue to the TypeScript queue-based implementation.

  ## Usage

      # Start a sequential worker for a function
      {:ok, pid} = ClaudeCode.Utils.Sequential.start_link(fn arg ->
        expensive_operation(arg)
      end)

      # Call it concurrently — execution is serialised under the hood
      task1 = Task.async(fn -> ClaudeCode.Utils.Sequential.call(pid, "a") end)
      task2 = Task.async(fn -> ClaudeCode.Utils.Sequential.call(pid, "b") end)
      [result1, result2] = Task.await_many([task1, task2])

  ## Notes

  Unlike the TypeScript version (which queues calls in a JS event-loop
  microtask queue), this implementation serialises calls via a `GenServer`
  process.  The function is executed synchronously inside the GenServer —
  long-running functions will block subsequent callers but preserve order.
  """

  use GenServer

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Starts a sequential wrapper around `fun`.

  `fun` must be an arity-1 function.  All calls are serialised through a
  single `GenServer` process.

  Returns `{:ok, pid}`.
  """
  @spec start_link((term() -> term()), keyword()) :: {:ok, pid()}
  def start_link(fun, opts \\ []) when is_function(fun, 1) do
    GenServer.start_link(__MODULE__, fun, opts)
  end

  @doc """
  Calls the wrapped function with `arg`, waiting for the result.

  Calls are serialised; if another call is in progress, this one blocks
  until the previous call completes.

  `timeout` defaults to 5 000 ms (GenServer default).  Pass `:infinity` for
  very long-running operations.
  """
  @spec call(pid() | atom(), term(), timeout()) :: term()
  def call(pid, arg, timeout \\ 5_000) do
    GenServer.call(pid, {:run, arg}, timeout)
  end

  @doc """
  Stops the sequential worker.
  """
  @spec stop(pid() | atom()) :: :ok
  def stop(pid) do
    GenServer.stop(pid)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(fun), do: {:ok, fun}

  @impl true
  def handle_call({:run, arg}, _from, fun) do
    result =
      try do
        {:ok, fun.(arg)}
      rescue
        error -> {:error, error}
      end

    {:reply, result, fun}
  end
end
