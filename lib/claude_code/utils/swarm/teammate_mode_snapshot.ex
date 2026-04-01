defmodule ClaudeCode.Utils.Swarm.TeammateModeSnapshot do
  @moduledoc """
  Captures and holds the teammate execution mode at session startup.

  Ported from: src/utils/swarm/backends/teammateModeSnapshot.ts

  ## Modes

  - `:auto` — auto-detect based on environment (default)
  - `:tmux` — always use tmux pane backend
  - `:in_process` — always use in-process backend

  The snapshot is captured once at session startup (via `capture/0`) and is
  thereafter immutable for the lifetime of the session, regardless of runtime
  config changes.  A CLI `--teammate-mode` flag can override the config value.

  ## Storage

  The mode is stored in an ETS table to make it accessible without passing
  it through every call chain.
  """

  require Logger

  @type teammate_mode :: :auto | :tmux | :in_process

  @ets_table :claude_teammate_mode_snapshot

  # ── Public API ─────────────────────────────────────────────────────────

  @doc "Set a CLI override for teammate mode (must be called before `capture/0`)."
  @spec set_cli_override(teammate_mode()) :: :ok
  def set_cli_override(mode) when mode in [:auto, :tmux, :in_process] do
    ensure_table()
    :ets.insert(@ets_table, {:cli_override, mode})
    :ok
  end

  @doc "Get the CLI override, or nil if not set."
  @spec get_cli_override() :: teammate_mode() | nil
  def get_cli_override do
    ensure_table()

    case :ets.lookup(@ets_table, :cli_override) do
      [{_, mode}] -> mode
      [] -> nil
    end
  end

  @doc """
  Clear the CLI override and update the snapshot to `new_mode`.

  Called when the user changes the setting in the UI.
  """
  @spec clear_cli_override(teammate_mode()) :: :ok
  def clear_cli_override(new_mode) when new_mode in [:auto, :tmux, :in_process] do
    ensure_table()
    :ets.delete(@ets_table, :cli_override)
    :ets.insert(@ets_table, {:initial_mode, new_mode})
    Logger.debug("[TeammateModeSnapshot] CLI override cleared, new mode: #{new_mode}")
    :ok
  end

  @doc """
  Capture the teammate mode at session startup.

  CLI override takes precedence over config.  If neither is set, defaults
  to `:auto`.
  """
  @spec capture() :: :ok
  def capture do
    mode =
      case get_cli_override() do
        nil ->
          # Read from application config
          Application.get_env(:claude_code, :teammate_mode, :auto)

        cli_mode ->
          cli_mode
      end

    ensure_table()
    :ets.insert(@ets_table, {:initial_mode, mode})
    Logger.debug("[TeammateModeSnapshot] Captured mode: #{mode}")
    :ok
  end

  @doc """
  Return the teammate mode snapshot.

  Calls `capture/0` lazily if not yet initialised.
  """
  @spec get() :: teammate_mode()
  def get do
    ensure_table()

    case :ets.lookup(@ets_table, :initial_mode) do
      [{_, mode}] ->
        mode

      [] ->
        Logger.warning(
          "[TeammateModeSnapshot] get/0 called before capture/0 — this indicates an init bug"
        )

        capture()
        get()
    end
  end

  @doc "Reset all snapshot state. Used for testing."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
