defmodule ClaudeCode.Utils.Permissions.AutoModeState do
  @moduledoc """
  Auto-mode (TRANSCRIPT_CLASSIFIER) state management.

  Ported from: src/utils/permissions/autoModeState.ts

  Holds three module-level flags that control auto-mode lifecycle:

  - **active** — set to `true` while an auto-mode session is running
  - **flag_cli** — `true` when `--auto` was passed on the CLI
  - **circuit_broken** — `true` when GrowthBook has returned
    `tengu_auto_mode_config.enabled = "disabled"`, disabling auto-mode for
    the remainder of the session

  State is stored in an ETS table so it survives GenServer restarts and is
  accessible process-wide without message passing.

  In the TypeScript source these are module-level `let` variables.  Using a
  GenServer + ETS gives the same isolation semantics in Elixir.
  """

  use GenServer

  @table :auto_mode_state_ets

  # ── Client API ────────────────────────────────────────────────────────────

  @doc "Starts the AutoModeState GenServer."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc "Sets whether auto-mode is currently active."
  @spec set_active(boolean()) :: :ok
  def set_active(active) do
    :ets.insert(@table, {:auto_mode_active, active})
    :ok
  end

  @doc "Returns true when auto-mode is currently active."
  @spec active?() :: boolean()
  def active? do
    case :ets.lookup(@table, :auto_mode_active) do
      [{_, v}] -> v
      [] -> false
    end
  end

  @doc "Sets whether the `--auto` CLI flag was passed."
  @spec set_flag_cli(boolean()) :: :ok
  def set_flag_cli(passed) do
    :ets.insert(@table, {:auto_mode_flag_cli, passed})
    :ok
  end

  @doc "Returns true when `--auto` was passed on the CLI."
  @spec flag_cli?() :: boolean()
  def flag_cli? do
    case :ets.lookup(@table, :auto_mode_flag_cli) do
      [{_, v}] -> v
      [] -> false
    end
  end

  @doc """
  Sets the circuit-breaker flag.

  When `true`, auto-mode is disabled for the remainder of the session even if
  `set_active(true)` is called.
  """
  @spec set_circuit_broken(boolean()) :: :ok
  def set_circuit_broken(broken) do
    :ets.insert(@table, {:auto_mode_circuit_broken, broken})
    :ok
  end

  @doc "Returns true when the auto-mode circuit breaker is engaged."
  @spec circuit_broken?() :: boolean()
  def circuit_broken? do
    case :ets.lookup(@table, :auto_mode_circuit_broken) do
      [{_, v}] -> v
      [] -> false
    end
  end

  @doc "Resets all state to defaults. Intended for use in tests only."
  @spec reset_for_testing() :: :ok
  def reset_for_testing do
    :ets.insert(@table, {:auto_mode_active, false})
    :ets.insert(@table, {:auto_mode_flag_cli, false})
    :ets.insert(@table, {:auto_mode_circuit_broken, false})
    :ok
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, {:read_concurrency, true}])
    :ets.insert(@table, {:auto_mode_active, false})
    :ets.insert(@table, {:auto_mode_flag_cli, false})
    :ets.insert(@table, {:auto_mode_circuit_broken, false})
    {:ok, %{}}
  end
end
