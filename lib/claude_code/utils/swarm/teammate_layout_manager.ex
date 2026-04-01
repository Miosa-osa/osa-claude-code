defmodule ClaudeCode.Utils.Swarm.TeammateLayoutManager do
  @moduledoc """
  Teammate pane layout management and color assignment.

  Ported from: src/utils/swarm/teammateLayoutManager.ts

  ## Responsibilities

  - Assign unique colors to teammates in round-robin order.
  - Delegate pane creation, border styling, and command dispatch to the
    appropriate backend (tmux or iTerm2).

  ## Color assignments

  Colors are tracked in an ETS table keyed by teammate ID.  The table is
  created lazily on first use.  `clear_teammate_colors/0` resets the table
  (called during team cleanup).

  ## Backend delegation

  All pane operations delegate to the detected `PaneBackend` via the
  `BackendRegistry`.  If no pane backend is available (in-process mode) the
  functions are no-ops and return `{:ok, nil}`.
  """

  require Logger

  @ets_table :claude_teammate_colors
  @agent_colors ~w(blue green yellow red cyan magenta white orange)

  # ── Color management ─────────────────────────────────────────────────────

  @doc """
  Assign a unique color to a teammate from the available palette.
  Colors are assigned in round-robin order and cached in ETS.
  """
  @spec assign_teammate_color(String.t()) :: String.t()
  def assign_teammate_color(teammate_id) do
    ensure_table()

    case :ets.lookup(@ets_table, {:color, teammate_id}) do
      [{_, color}] ->
        color

      [] ->
        index = current_color_index()
        color = Enum.at(@agent_colors, rem(index, length(@agent_colors)))
        :ets.insert(@ets_table, {{:color, teammate_id}, color})
        :ets.insert(@ets_table, {:color_index, index + 1})
        color
    end
  end

  @doc """
  Return the assigned color for a teammate, or nil if not assigned.
  """
  @spec get_teammate_color(String.t()) :: String.t() | nil
  def get_teammate_color(teammate_id) do
    ensure_table()

    case :ets.lookup(@ets_table, {:color, teammate_id}) do
      [{_, color}] -> color
      [] -> nil
    end
  end

  @doc """
  Clear all teammate color assignments and reset the round-robin index.
  Called during team cleanup.
  """
  @spec clear_teammate_colors() :: :ok
  def clear_teammate_colors do
    ensure_table()
    :ets.match_delete(@ets_table, {{:color, :_}, :_})
    :ets.insert(@ets_table, {:color_index, 0})
    :ok
  end

  # ── Environment detection ─────────────────────────────────────────────────

  @doc """
  Check whether we are running inside a tmux session.

  Checks the `TMUX` environment variable captured at process start.
  """
  @spec is_inside_tmux?() :: boolean()
  def is_inside_tmux? do
    ClaudeCode.Utils.Swarm.BackendDetection.is_inside_tmux?()
  end

  # ── Pane operations ───────────────────────────────────────────────────────

  @doc """
  Create a new teammate pane in the swarm view.

  Delegates to the detected backend.  Returns `{:ok, %{pane_id, is_first_teammate}}`
  on success, `{:error, reason}` if no pane backend is available.
  """
  @spec create_teammate_pane_in_swarm_view(String.t(), String.t()) ::
          {:ok, %{pane_id: String.t(), is_first_teammate: boolean()}} | {:error, String.t()}
  def create_teammate_pane_in_swarm_view(teammate_name, teammate_color) do
    case ClaudeCode.Utils.Swarm.BackendRegistry.detect_and_get_backend() do
      {:ok, backend} ->
        backend.create_teammate_pane_in_swarm_view(teammate_name, teammate_color)

      {:error, reason} ->
        Logger.debug("[TeammateLayoutManager] No pane backend: #{reason}")
        {:error, reason}
    end
  end

  @doc """
  Enable pane border status for a window.

  Delegates to the detected backend.
  """
  @spec enable_pane_border_status(String.t() | nil, boolean()) :: :ok
  def enable_pane_border_status(window_target \\ nil, use_swarm_socket \\ false) do
    case ClaudeCode.Utils.Swarm.BackendRegistry.detect_and_get_backend() do
      {:ok, backend} ->
        backend.enable_pane_border_status(window_target, use_swarm_socket)
        :ok

      {:error, _} ->
        :ok
    end
  end

  @doc """
  Send a command to a specific pane.

  Delegates to the detected backend.
  """
  @spec send_command_to_pane(String.t(), String.t(), boolean()) :: :ok
  def send_command_to_pane(pane_id, command, use_swarm_socket \\ false) do
    case ClaudeCode.Utils.Swarm.BackendRegistry.detect_and_get_backend() do
      {:ok, backend} ->
        backend.send_command_to_pane(pane_id, command, use_swarm_socket)
        :ok

      {:error, _} ->
        :ok
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])
        :ets.insert(@ets_table, {:color_index, 0})

      _ ->
        :ok
    end
  rescue
    # Race condition — table was just created by another process
    _ -> :ok
  end

  defp current_color_index do
    ensure_table()

    case :ets.lookup(@ets_table, :color_index) do
      [{_, index}] -> index
      [] -> 0
    end
  end
end
