defmodule ClaudeCode.Utils.Settings.InternalWrites do
  @moduledoc """
  Tracks timestamps of in-process settings-file writes so the file-system
  watcher in `ChangeDetector` can ignore its own echoes.

  Extracted from `ChangeDetector` to break the circular dependency:
    `Settings` → (needs to mark before write) → `ChangeDetector`
    `ChangeDetector` → (needs to check on fs event) → `InternalWrites`

  State is held in a named ETS table owned by this module's GenServer so it
  survives process restarts and is accessible from any process without message
  passing.
  """

  use GenServer

  @table __MODULE__

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Mark `path` as being written by this process right now."
  @spec mark_internal_write(String.t()) :: :ok
  def mark_internal_write(path) do
    :ets.insert(@table, {path, System.monotonic_time(:millisecond)})
    :ok
  end

  @doc """
  Returns `true` and **consumes** the mark if `path` was marked within the
  last `window_ms` milliseconds.  Consuming prevents a single mark from
  suppressing multiple subsequent external changes to the same file.
  """
  @spec consume_internal_write(String.t(), non_neg_integer()) :: boolean()
  def consume_internal_write(path, window_ms) do
    case :ets.lookup(@table, path) do
      [{^path, ts}] ->
        age = System.monotonic_time(:millisecond) - ts

        if age < window_ms do
          :ets.delete(@table, path)
          true
        else
          false
        end

      [] ->
        false
    end
  end

  @doc "Clear all tracked internal writes (used during dispose/test teardown)."
  @spec clear_internal_writes() :: :ok
  def clear_internal_writes do
    :ets.delete_all_objects(@table)
    :ok
  end

  # ---------------------------------------------------------------------------
  # GenServer lifecycle
  # ---------------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set])
    {:ok, %{}}
  end
end
