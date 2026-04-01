defmodule ClaudeCode.Utils.Swarm.Backends.ITermBackend do
  @moduledoc """
  iTerm2 pane backend for swarm teammate management.

  Ported from: src/utils/swarm/backends/ITermBackend.ts

  ## Overview

  Implements the `PaneBackend` interface using iTerm2's native split-pane
  feature via the `it2` CLI tool.

  ## Layout strategy

  - First teammate: vertical split (`-v`) from the leader's session (read
    from `ITERM_SESSION_ID` env var).
  - Subsequent teammates: horizontal split from the last teammate's session,
    producing a vertical stack on the right.

  ## Dead-session recovery

  If a split fails targeting a teammate session, we check whether that session
  is still listed.  If it is confirmed dead, we prune it and retry with the
  previous session.  This is bounded at O(N+1) iterations.

  ## Performance note

  Setting pane colours and titles is a no-op in this backend because each
  `it2` call spawns a Python process and the overhead would be significant.

  ## hide/show

  Not supported — iTerm2 has no equivalent to tmux `break-pane` / `join-pane`.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.BackendDetection

  @type pane_id :: String.t()
  @type color_name :: String.t()

  @type create_pane_result :: %{
          pane_id: pane_id(),
          is_first_teammate: boolean()
        }

  # ETS for module-level mutable state
  @ets_table :claude_iterm_backend_state

  # ── Behaviour callbacks ────────────────────────────────────────────────

  @doc "Return `:iterm2`."
  def type, do: :iterm2

  @doc "Return `\"iTerm2\"`."
  def display_name, do: "iTerm2"

  @doc "Return `false` — iTerm2 does not support hide/show."
  def supports_hide_show?, do: false

  @doc "Return true when inside iTerm2 and the `it2` CLI is available."
  @spec is_available?() :: boolean()
  def is_available? do
    in_iterm = BackendDetection.is_in_iterm2?()
    Logger.debug("[ITermBackend] is_available? check: in_iterm=#{in_iterm}")

    if !in_iterm do
      Logger.debug("[ITermBackend] is_available?: false (not in iTerm2)")
      false
    else
      it2_avail = BackendDetection.is_it2_cli_available?()
      Logger.debug("[ITermBackend] is_available?: #{it2_avail}")
      it2_avail
    end
  end

  @doc "Return true when running inside iTerm2."
  @spec is_running_inside?() :: boolean()
  def is_running_inside? do
    result = BackendDetection.is_in_iterm2?()
    Logger.debug("[ITermBackend] is_running_inside?: #{result}")
    result
  end

  # ── Pane creation ─────────────────────────────────────────────────────

  @doc """
  Create a new teammate pane in the swarm view.

  Uses `it2 session split` with `-s` flag to target a specific session for
  reliable layout even if the user clicks on different panes.

  Retries when the target session is found to be dead (dead-session recovery).
  """
  @spec create_teammate_pane_in_swarm_view(String.t(), color_name()) ::
          {:ok, create_pane_result()} | {:error, String.t()}
  def create_teammate_pane_in_swarm_view(name, color) do
    Logger.debug("[ITermBackend] create_teammate_pane_in_swarm_view called for #{name} with color #{color}")
    do_create_pane(name, color)
  end

  defp do_create_pane(name, _color) do
    ensure_table()
    do_create_pane_loop(name, 0)
  end

  defp do_create_pane_loop(name, _attempt) do
    ensure_table()
    first_used = :ets.lookup(@ets_table, :first_pane_used) != []
    is_first_teammate = !first_used
    teammate_session_ids = get_teammate_session_ids()

    Logger.debug("[ITermBackend] Creating pane: is_first=#{is_first_teammate}, existing=#{length(teammate_session_ids)}")

    {split_args, targeted_id} =
      if is_first_teammate do
        leader_id = get_leader_session_id()

        if leader_id do
          Logger.debug("[ITermBackend] First split from leader session: #{leader_id}")
          {["session", "split", "-v", "-s", leader_id], nil}
        else
          Logger.debug("[ITermBackend] First split from active session (no leader ID)")
          {["session", "split", "-v"], nil}
        end
      else
        last_id = List.last(teammate_session_ids)

        if last_id do
          Logger.debug("[ITermBackend] Subsequent split from teammate session: #{last_id}")
          {["session", "split", "-s", last_id], last_id}
        else
          Logger.debug("[ITermBackend] Subsequent split from active session (no teammate ID)")
          {["session", "split"], nil}
        end
      end

    case run_it2(split_args) do
      {_, 0, stdout} ->
        if is_first_teammate do
          :ets.insert(@ets_table, {:first_pane_used, true})
        end

        pane_id = parse_split_output(stdout)

        if pane_id == "" do
          {:error, "Failed to parse session ID from split output: #{stdout}"}
        else
          Logger.debug("[ITermBackend] Created teammate pane for #{name}: #{pane_id}")
          add_teammate_session_id(pane_id)
          {:ok, %{pane_id: pane_id, is_first_teammate: is_first_teammate}}
        end

      {_, _code, stderr} when targeted_id != nil ->
        # Check if targeted session is dead
        case run_it2(["session", "list"]) do
          {_, 0, list_out} when is_binary(list_out) ->
            if !String.contains?(list_out, targeted_id) do
              # Confirmed dead — prune and retry
              Logger.debug("[ITermBackend] Split failed targeting dead session #{targeted_id}, pruning and retrying: #{stderr}")
              remove_teammate_session_id(targeted_id)

              if get_teammate_session_ids() == [] do
                :ets.delete(@ets_table, :first_pane_used)
              end

              do_create_pane_loop(name, 0)
            else
              {:error, "Failed to create iTerm2 split pane: #{stderr}"}
            end

          _ ->
            {:error, "Failed to create iTerm2 split pane: #{stderr}"}
        end

      {_, _code, stderr} ->
        {:error, "Failed to create iTerm2 split pane: #{stderr}"}
    end
  end

  # ── Pane commands ─────────────────────────────────────────────────────

  @doc "Send a command to a pane via `it2 session run`."
  @spec send_command_to_pane(pane_id(), String.t(), boolean()) ::
          :ok | {:error, String.t()}
  def send_command_to_pane(pane_id, command, _use_external \\ false) do
    args =
      if pane_id && pane_id != "" do
        ["session", "run", "-s", pane_id, command]
      else
        ["session", "run", command]
      end

    case run_it2(args) do
      {_, 0, _} -> :ok
      {_, _, stderr} -> {:error, "Failed to send command to iTerm2 pane #{pane_id}: #{stderr}"}
    end
  end

  @doc "No-op — colour setting is skipped for performance (each it2 call spawns Python)."
  @spec set_pane_border_color(pane_id(), color_name(), boolean()) :: :ok
  def set_pane_border_color(_pane_id, _color, _use_external \\ false), do: :ok

  @doc "No-op — title setting is skipped for performance."
  @spec set_pane_title(pane_id(), String.t(), color_name(), boolean()) :: :ok
  def set_pane_title(_pane_id, _name, _color, _use_external \\ false), do: :ok

  @doc "No-op — iTerm2 shows titles in tabs automatically."
  @spec enable_pane_border_status(String.t() | nil, boolean()) :: :ok
  def enable_pane_border_status(_window_target \\ nil, _use_external \\ false), do: :ok

  @doc "No-op — iTerm2 handles pane balancing automatically."
  @spec rebalance_panes(String.t(), boolean()) :: :ok
  def rebalance_panes(_window_target, _has_leader) do
    Logger.debug("[ITermBackend] Pane rebalancing not implemented for iTerm2")
    :ok
  end

  @doc "Kill a pane with `it2 session close -f`."
  @spec kill_pane(pane_id(), boolean()) :: boolean()
  def kill_pane(pane_id, _use_external \\ false) do
    result_code =
      case run_it2(["session", "close", "-f", "-s", pane_id]) do
        {_, 0, _} -> 0
        {_, code, _} -> code
      end

    remove_teammate_session_id(pane_id)
    if get_teammate_session_ids() == [], do: :ets.delete(@ets_table, :first_pane_used)

    result_code == 0
  end

  @doc "No-op — not supported in iTerm2."
  @spec hide_pane(pane_id(), boolean()) :: boolean()
  def hide_pane(_pane_id, _use_external \\ false) do
    Logger.debug("[ITermBackend] hide_pane not supported in iTerm2")
    false
  end

  @doc "No-op — not supported in iTerm2."
  @spec show_pane(pane_id(), String.t(), boolean()) :: boolean()
  def show_pane(_pane_id, _target, _use_external \\ false) do
    Logger.debug("[ITermBackend] show_pane not supported in iTerm2")
    false
  end

  # ── Private helpers ────────────────────────────────────────────────────

  defp get_leader_session_id do
    iterm_session_id = System.get_env("ITERM_SESSION_ID")

    if iterm_session_id do
      case String.split(iterm_session_id, ":", parts: 2) do
        [_, uuid] -> uuid
        _ -> nil
      end
    else
      nil
    end
  end

  defp parse_split_output(output) do
    case Regex.run(~r/Created new pane:\s*(.+)/, output) do
      [_, match] -> String.trim(match)
      _ -> ""
    end
  end

  defp run_it2(args) do
    case System.cmd("it2", args, stderr_to_stdout: false) do
      {stdout, 0} -> {stdout, 0, stdout}
      {stderr, code} -> {stderr, code, stderr}
    end
  rescue
    _ -> {"it2 not found", 1, "it2 not found"}
  end

  # ── ETS state helpers ──────────────────────────────────────────────────

  defp get_teammate_session_ids do
    ensure_table()

    case :ets.lookup(@ets_table, :teammate_session_ids) do
      [{_, ids}] -> ids
      [] -> []
    end
  end

  defp add_teammate_session_id(id) do
    ensure_table()
    existing = get_teammate_session_ids()
    :ets.insert(@ets_table, {:teammate_session_ids, existing ++ [id]})
  end

  defp remove_teammate_session_id(id) do
    ensure_table()
    existing = get_teammate_session_ids()
    :ets.insert(@ets_table, {:teammate_session_ids, List.delete(existing, id)})
  end

  @doc "Reset iterm backend state. Used in tests."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined -> :ets.new(@ets_table, [:named_table, :public, :set])
      _ -> :ok
    end
  rescue
    _ -> :ok
  end
end
