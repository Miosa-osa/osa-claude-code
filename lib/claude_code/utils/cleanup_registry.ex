defmodule ClaudeCode.Utils.CleanupRegistry do
  @moduledoc """
  Global registry for cleanup functions that run during graceful shutdown.

  Ported from: src/utils/cleanupRegistry.ts

  ## Overview

  Maintains a set of zero-arity async cleanup functions.  Callers register a
  function and receive an unregister callback in return.  During shutdown,
  `run_cleanup_functions/0` runs all registered functions concurrently.

  In Elixir, the registry is backed by an ETS set owned by a simple
  `GenServer` process.  Each cleanup function is stored under a unique
  reference key so that the returned unregister callback can remove it with
  O(1) ETS delete.

  ## Key Functions

    * `start_link/1` — Starts the registry process (call from your supervisor).
    * `register_cleanup/1` — Register a `(-> any)` cleanup function.
    * `run_cleanup_functions/0` — Run all registered functions concurrently.

  ## Example

      {:ok, _pid} = ClaudeCode.Utils.CleanupRegistry.start_link([])

      unregister = ClaudeCode.Utils.CleanupRegistry.register_cleanup(fn ->
        IO.puts("cleanup!")
      end)

      ClaudeCode.Utils.CleanupRegistry.run_cleanup_functions()
      # => prints "cleanup!"

      unregister.()   # remove the handler before next run
  """

  use GenServer

  @table :claude_cleanup_registry

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Starts the cleanup registry GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  @doc """
  Registers `cleanup_fn` to run during graceful shutdown.

  Returns a zero-arity unregister function that removes the handler when called.
  """
  @spec register_cleanup((() -> any())) :: (() -> :ok)
  def register_cleanup(cleanup_fn) when is_function(cleanup_fn, 0) do
    ref = make_ref()
    :ets.insert(@table, {ref, cleanup_fn})

    fn ->
      :ets.delete(@table, ref)
      :ok
    end
  end

  @doc """
  Runs all registered cleanup functions concurrently.

  Each function is spawned as a `Task`.  `run_cleanup_functions/0` waits for
  all tasks to finish (with a 30-second timeout per task).
  """
  @spec run_cleanup_functions() :: :ok
  def run_cleanup_functions do
    fns =
      :ets.tab2list(@table)
      |> Enum.map(fn {_ref, f} -> f end)

    fns
    |> Enum.map(&Task.async/1)
    |> Task.await_many(30_000)

    :ok
  rescue
    _ -> :ok
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :set, :public])
    {:ok, %{}}
  end
end
