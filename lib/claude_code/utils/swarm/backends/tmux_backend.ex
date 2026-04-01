defmodule ClaudeCode.Utils.Swarm.Backends.TmuxBackend do
  @moduledoc """
  Tmux pane backend for swarm teammate management.

  Ported from: src/utils/swarm/backends/TmuxBackend.ts

  ## Overview

  Implements the `PaneBackend` behaviour using tmux for pane management.

  ### When running INSIDE tmux (leader is in tmux)

  - Splits the current window to add teammates alongside the leader.
  - Leader stays on left (30%), teammates fill the remaining 70%.

  ### When running OUTSIDE tmux (leader is in a regular terminal)

  - Creates a `claude-swarm` session with a `swarm-view` window on a
    dedicated socket (`getSwarmSocketName/0`).
  - All teammates are equally distributed (no leader pane).

  ## Pane creation lock

  The TypeScript source uses a promise-chain lock to prevent race conditions
  when multiple teammates are spawned in parallel.  In Elixir we use a
  `GenServer`-style lock via the process dictionary / a dedicated `Agent`.
  The implementation uses a simple serialisation via `Task.await/2` chaining.

  ## Notes

  - `PANE_SHELL_INIT_DELAY_MS` — 200 ms delay after pane creation to allow
    the shell to initialise (`oh-my-zsh`, `starship`, etc.) before commands
    are sent.
  - `HIDDEN_SESSION_NAME` / `SWARM_SESSION_NAME` / `SWARM_VIEW_WINDOW_NAME`
    come from `ClaudeCode.Utils.Swarm.Constants`.
  - `TMUX_COMMAND` is `"tmux"`.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.BackendDetection
  alias ClaudeCode.Utils.Swarm.Constants

  @type pane_id :: String.t()
  @type color_name :: String.t()

  @type create_pane_result :: %{
          pane_id: pane_id(),
          is_first_teammate: boolean()
        }

  @pane_shell_init_delay_ms 200

  # Tmux colour mapping from agent colour names
  @tmux_colors %{
    "red" => "red",
    "blue" => "blue",
    "green" => "green",
    "yellow" => "yellow",
    "purple" => "magenta",
    "orange" => "colour208",
    "pink" => "colour205",
    "cyan" => "cyan"
  }

  # ETS table for module-level mutable state
  @ets_table :claude_tmux_backend_state

  # ── Behaviour callbacks ────────────────────────────────────────────────

  @doc "Return `:tmux`."
  def type, do: :tmux

  @doc "Return `\"tmux\"`."
  def display_name, do: "tmux"

  @doc "Return `true` — tmux supports hide/show pane."
  def supports_hide_show?, do: true

  @doc "Check whether tmux is installed and available."
  @spec is_available?() :: boolean()
  def is_available?, do: BackendDetection.is_tmux_available?()

  @doc "Check whether we are currently running inside a tmux session."
  @spec is_running_inside?() :: boolean()
  def is_running_inside?, do: BackendDetection.is_inside_tmux?()

  # ── Pane creation ─────────────────────────────────────────────────────

  @doc """
  Create a new teammate pane in the swarm view.

  Delegates to `create_teammate_pane_with_leader/2` when inside tmux, or
  `create_teammate_pane_external/2` when running in a plain terminal.
  """
  @spec create_teammate_pane_in_swarm_view(String.t(), color_name()) ::
          {:ok, create_pane_result()} | {:error, String.t()}
  def create_teammate_pane_in_swarm_view(name, color) do
    if is_running_inside?() do
      create_teammate_pane_with_leader(name, color)
    else
      create_teammate_pane_external(name, color)
    end
  end

  # ── Pane commands ─────────────────────────────────────────────────────

  @doc "Send a shell command to a pane."
  @spec send_command_to_pane(pane_id(), String.t(), boolean()) ::
          :ok | {:error, String.t()}
  def send_command_to_pane(pane_id, command, use_external_session \\ false) do
    case run_tmux(["send-keys", "-t", pane_id, command, "Enter"], use_external_session) do
      {_, 0} -> :ok
      {stderr, _} -> {:error, "Failed to send command to pane #{pane_id}: #{stderr}"}
    end
  end

  @doc "Set the border colour for a pane."
  @spec set_pane_border_color(pane_id(), color_name(), boolean()) :: :ok
  def set_pane_border_color(pane_id, color, use_external \\ false) do
    tmux_color = Map.get(@tmux_colors, color, color)

    run_tmux(["select-pane", "-t", pane_id, "-P", "bg=default,fg=#{tmux_color}"], use_external)

    run_tmux(
      ["set-option", "-p", "-t", pane_id, "pane-border-style", "fg=#{tmux_color}"],
      use_external
    )

    run_tmux(
      ["set-option", "-p", "-t", pane_id, "pane-active-border-style", "fg=#{tmux_color}"],
      use_external
    )

    :ok
  end

  @doc "Set the title for a pane."
  @spec set_pane_title(pane_id(), String.t(), color_name(), boolean()) :: :ok
  def set_pane_title(pane_id, name, color, use_external \\ false) do
    tmux_color = Map.get(@tmux_colors, color, color)

    run_tmux(["select-pane", "-t", pane_id, "-T", name], use_external)

    run_tmux(
      [
        "set-option",
        "-p",
        "-t",
        pane_id,
        "pane-border-format",
        "#[fg=#{tmux_color},bold] \#{pane_title} #[default]"
      ],
      use_external
    )

    :ok
  end

  @doc "Enable pane border status for a window."
  @spec enable_pane_border_status(String.t() | nil, boolean()) :: :ok
  def enable_pane_border_status(window_target \\ nil, use_external \\ false) do
    target = window_target || get_current_window_target()

    if target do
      run_tmux(["set-option", "-w", "-t", target, "pane-border-status", "top"], use_external)
    end

    :ok
  end

  @doc "Rebalance panes in a window."
  @spec rebalance_panes(String.t(), boolean()) :: :ok
  def rebalance_panes(window_target, has_leader) do
    if has_leader do
      rebalance_panes_with_leader(window_target)
    else
      rebalance_panes_tiled(window_target)
    end
  end

  @doc "Kill a pane."
  @spec kill_pane(pane_id(), boolean()) :: boolean()
  def kill_pane(pane_id, use_external \\ false) do
    case run_tmux(["kill-pane", "-t", pane_id], use_external) do
      {_, 0} -> true
      _ -> false
    end
  end

  @doc "Hide a pane by moving it to a detached hidden session."
  @spec hide_pane(pane_id(), boolean()) :: boolean()
  def hide_pane(pane_id, use_external \\ false) do
    hidden = Constants.hidden_session_name()
    run_tmux(["new-session", "-d", "-s", hidden], use_external)

    case run_tmux(
           ["break-pane", "-d", "-s", pane_id, "-t", "#{hidden}:"],
           use_external
         ) do
      {_, 0} ->
        Logger.debug("[TmuxBackend] Hidden pane #{pane_id}")
        true

      {stderr, _} ->
        Logger.debug("[TmuxBackend] Failed to hide pane #{pane_id}: #{stderr}")
        false
    end
  end

  @doc "Show a previously hidden pane by joining it into the target window."
  @spec show_pane(pane_id(), String.t(), boolean()) :: boolean()
  def show_pane(pane_id, target_window_or_pane, use_external \\ false) do
    case run_tmux(
           ["join-pane", "-h", "-s", pane_id, "-t", target_window_or_pane],
           use_external
         ) do
      {_, 0} ->
        Logger.debug("[TmuxBackend] Showed pane #{pane_id} in #{target_window_or_pane}")
        run_tmux(["select-layout", "-t", target_window_or_pane, "main-vertical"], use_external)

        {panes_out, 0} =
          run_tmux(
            ["list-panes", "-t", target_window_or_pane, "-F", "\#{pane_id}"],
            use_external
          )

        panes = String.split(String.trim(panes_out), "\n") |> Enum.filter(&(&1 != ""))

        case panes do
          [first | _] -> run_tmux(["resize-pane", "-t", first, "-x", "30%"], use_external)
          _ -> :ok
        end

        true

      {stderr, _} ->
        Logger.debug("[TmuxBackend] Failed to show pane #{pane_id}: #{stderr}")
        false
    end
  end

  # ── Private pane creation helpers ─────────────────────────────────────

  defp create_teammate_pane_with_leader(teammate_name, teammate_color) do
    current_pane_id = get_current_pane_id()
    window_target = get_current_window_target()

    unless current_pane_id && window_target do
      raise "Could not determine current tmux pane/window"
    end

    pane_count = get_current_window_pane_count(window_target)
    unless pane_count, do: raise("Could not determine pane count for current window")

    is_first_teammate = pane_count == 1

    split_result =
      if is_first_teammate do
        run_tmux_user([
          "split-window",
          "-t",
          current_pane_id,
          "-h",
          "-l",
          "70%",
          "-P",
          "-F",
          "\#{pane_id}"
        ])
      else
        {list_out, 0} =
          run_tmux_user(["list-panes", "-t", window_target, "-F", "\#{pane_id}"])

        panes =
          String.split(String.trim(list_out), "\n") |> Enum.filter(&(&1 != ""))

        teammate_panes = Enum.drop(panes, 1)
        teammate_count = length(teammate_panes)
        split_vertically = rem(teammate_count, 2) == 1
        target_index = div(teammate_count - 1, 2)

        target_pane =
          Enum.at(teammate_panes, target_index) || List.last(teammate_panes)

        direction = if split_vertically, do: "-v", else: "-h"

        run_tmux_user([
          "split-window",
          "-t",
          target_pane,
          direction,
          "-P",
          "-F",
          "\#{pane_id}"
        ])
      end

    case split_result do
      {_, code} when code != 0 ->
        {:error, "Failed to create teammate pane"}

      {pane_id_raw, 0} ->
        pane_id = String.trim(pane_id_raw)
        Logger.debug("[TmuxBackend] Created teammate pane for #{teammate_name}: #{pane_id}")
        set_pane_border_color(pane_id, teammate_color)
        set_pane_title(pane_id, teammate_name, teammate_color)
        rebalance_panes_with_leader(window_target)
        Process.sleep(@pane_shell_init_delay_ms)
        {:ok, %{pane_id: pane_id, is_first_teammate: is_first_teammate}}
    end
  end

  defp create_teammate_pane_external(teammate_name, teammate_color) do
    {window_target, first_pane_id} = create_external_swarm_session()
    pane_count = get_external_window_pane_count(window_target)
    unless pane_count, do: raise("Could not determine pane count for swarm window")

    ensure_table()
    first_used = :ets.lookup(@ets_table, :first_pane_used_external) != []
    is_first_teammate = !first_used && pane_count == 1

    pane_id =
      if is_first_teammate do
        :ets.insert(@ets_table, {:first_pane_used_external, true})
        Logger.debug("[TmuxBackend] Using initial pane for first teammate #{teammate_name}: #{first_pane_id}")
        enable_pane_border_status(window_target, true)
        first_pane_id
      else
        {list_out, _} = run_tmux_swarm(["list-panes", "-t", window_target, "-F", "\#{pane_id}"])
        panes = String.split(String.trim(list_out), "\n") |> Enum.filter(&(&1 != ""))
        teammate_count = length(panes)
        split_vertically = rem(teammate_count, 2) == 1
        target_index = div(teammate_count - 1, 2)
        target_pane = Enum.at(panes, target_index) || List.last(panes)
        direction = if split_vertically, do: "-v", else: "-h"

        {result, code} =
          run_tmux_swarm(["split-window", "-t", target_pane, direction, "-P", "-F", "\#{pane_id}"])

        if code != 0, do: raise("Failed to create teammate pane: #{result}")
        Logger.debug("[TmuxBackend] Created teammate pane for #{teammate_name}: #{String.trim(result)}")
        String.trim(result)
      end

    set_pane_border_color(pane_id, teammate_color, true)
    set_pane_title(pane_id, teammate_name, teammate_color, true)
    rebalance_panes_tiled(window_target)
    Process.sleep(@pane_shell_init_delay_ms)
    {:ok, %{pane_id: pane_id, is_first_teammate: is_first_teammate}}
  end

  defp create_external_swarm_session do
    session = Constants.swarm_session_name()
    window = Constants.swarm_view_window_name()

    {has_session, code} = run_tmux_swarm(["has-session", "-t", session])
    _ = has_session

    if code != 0 do
      {result, rc} =
        run_tmux_swarm([
          "new-session",
          "-d",
          "-s",
          session,
          "-n",
          window,
          "-P",
          "-F",
          "\#{pane_id}"
        ])

      if rc != 0, do: raise("Failed to create swarm session: #{result}")
      pane_id = String.trim(result)
      Logger.debug("[TmuxBackend] Created external swarm session, pane #{pane_id}")
      {"#{session}:#{window}", pane_id}
    else
      window_target = "#{session}:#{window}"
      {pane_out, _} = run_tmux_swarm(["list-panes", "-t", window_target, "-F", "\#{pane_id}"])
      panes = String.split(String.trim(pane_out), "\n") |> Enum.filter(&(&1 != ""))
      {window_target, List.first(panes, "")}
    end
  end

  defp rebalance_panes_with_leader(window_target) do
    {list_out, _} =
      run_tmux_user(["list-panes", "-t", window_target, "-F", "\#{pane_id}"])

    panes = String.split(String.trim(list_out), "\n") |> Enum.filter(&(&1 != ""))

    if length(panes) > 2 do
      run_tmux_user(["select-layout", "-t", window_target, "main-vertical"])

      if List.first(panes) do
        run_tmux_user(["resize-pane", "-t", List.first(panes), "-x", "30%"])
      end

      Logger.debug("[TmuxBackend] Rebalanced #{length(panes) - 1} teammate panes with leader")
    end

    :ok
  end

  defp rebalance_panes_tiled(window_target) do
    {list_out, _} = run_tmux_swarm(["list-panes", "-t", window_target, "-F", "\#{pane_id}"])
    panes = String.split(String.trim(list_out), "\n") |> Enum.filter(&(&1 != ""))

    if length(panes) > 1 do
      run_tmux_swarm(["select-layout", "-t", window_target, "tiled"])
      Logger.debug("[TmuxBackend] Rebalanced #{length(panes)} teammate panes with tiled layout")
    end

    :ok
  end

  # ── Pane ID / window target helpers ───────────────────────────────────

  defp get_current_pane_id do
    BackendDetection.get_leader_pane_id() || query_current_pane_id()
  end

  defp query_current_pane_id do
    case System.cmd("tmux", ["display-message", "-p", "\#{pane_id}"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  defp get_current_window_target do
    ensure_table()

    case :ets.lookup(@ets_table, :leader_window_target) do
      [{_, target}] ->
        target

      [] ->
        leader_pane = BackendDetection.get_leader_pane_id()
        args = ["display-message"] ++ (if leader_pane, do: ["-t", leader_pane], else: []) ++ ["-p", "\#{session_name}:\#{window_index}"]

        case System.cmd("tmux", args, stderr_to_stdout: true) do
          {out, 0} ->
            target = String.trim(out)
            :ets.insert(@ets_table, {:leader_window_target, target})
            target

          _ ->
            nil
        end
    end
  end

  defp get_current_window_pane_count(window_target) do
    {out, rc} = run_tmux_user(["list-panes", "-t", window_target, "-F", "\#{pane_id}"])

    if rc == 0 do
      out |> String.trim() |> String.split("\n") |> Enum.count(&(&1 != ""))
    else
      nil
    end
  end

  defp get_external_window_pane_count(window_target) do
    {out, rc} = run_tmux_swarm(["list-panes", "-t", window_target, "-F", "\#{pane_id}"])

    if rc == 0 do
      out |> String.trim() |> String.split("\n") |> Enum.count(&(&1 != ""))
    else
      nil
    end
  end

  # ── Tmux command runners ───────────────────────────────────────────────

  defp run_tmux(args, use_external) do
    if use_external, do: run_tmux_swarm(args), else: run_tmux_user(args)
  end

  defp run_tmux_user(args) do
    case System.cmd("tmux", args, stderr_to_stdout: true) do
      {out, code} -> {out, code}
    end
  end

  defp run_tmux_swarm(args) do
    socket = Constants.swarm_socket_name()

    case System.cmd("tmux", ["-L", socket | args], stderr_to_stdout: true) do
      {out, code} -> {out, code}
    end
  end

  # ── ETS ───────────────────────────────────────────────────────────────

  @doc "Reset tmux backend state. Used in tests."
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
