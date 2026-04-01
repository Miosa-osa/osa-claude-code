defmodule ClaudeCode.Utils.Swarm.Backends.PaneBackendExecutor do
  @moduledoc """
  Adapts a `PaneBackend` to the `TeammateExecutor` interface.

  Ported from: src/utils/swarm/backends/PaneBackendExecutor.ts

  ## Overview

  Wraps a pane backend (tmux or iTerm2) so it can be used through the same
  `TeammateExecutor` abstraction as `InProcessBackend`.

  ## Responsibilities

  - `spawn/2` — creates a pane, builds the Claude CLI command with teammate
    identity flags, and sends it to the pane via the backend.
  - `send_message/2` — writes a message to the teammate's file-based mailbox.
  - `terminate/2` — sends a graceful shutdown request via the mailbox.
  - `kill/1` — kills the pane via the backend.
  - `is_active?/1` — checks whether we have a record of the pane.

  ## Pane tracking

  Spawned teammates are tracked in an ETS table keyed by `agent_id`, storing
  `{pane_id, inside_tmux}`.  This allows `kill/1` to find the right pane and
  determine whether to use the swarm socket.

  ## Cleanup

  A cleanup handler is registered (via `Application.put_env`) when the first
  pane is spawned.  The real cleanup integration should hook into the process
  exit / SIGHUP flow.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.BackendDetection
  alias ClaudeCode.Utils.Swarm.SpawnUtils
  alias ClaudeCode.Utils.Swarm.TeammateMailbox

  @ets_table :claude_pane_backend_executor

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Spawn a teammate in a new pane using `backend`.

  `backend` must expose:
  - `create_teammate_pane_in_swarm_view(name, color)` → `{:ok, %{pane_id, is_first_teammate}}` | `{:error, reason}`
  - `enable_pane_border_status(nil, use_external)` → `:ok`
  - `send_command_to_pane(pane_id, command, use_external)` → `:ok` | `{:error, reason}`
  - `kill_pane(pane_id, use_external)` → `boolean()`
  """
  @spec spawn(atom(), map(), map()) ::
          %{required(:success) => boolean(), required(:agent_id) => String.t(), optional(:pane_id) => String.t(), optional(:error) => String.t()}
  def spawn(backend_module, config, context) do
    agent_id = format_agent_id(config.name, config.team_name)

    unless context do
      Logger.debug("[PaneBackendExecutor] spawn() called without context for #{config.name}")

      return(%{
        success: false,
        agent_id: agent_id,
        error: "PaneBackendExecutor not initialized. Provide context before spawn()."
      })
    end

    try do
      alias ClaudeCode.Utils.Swarm.TeammateLayoutManager

      teammate_color =
        Map.get(config, :color) || TeammateLayoutManager.assign_teammate_color(agent_id)

      pane_result = backend_module.create_teammate_pane_in_swarm_view(config.name, teammate_color)

      case pane_result do
        {:error, reason} ->
          Logger.debug("[PaneBackendExecutor] Failed to spawn #{agent_id}: #{reason}")
          %{success: false, agent_id: agent_id, error: reason}

        {:ok, %{pane_id: pane_id, is_first_teammate: is_first_teammate}} ->
          inside_tmux = BackendDetection.is_inside_tmux?()

          if is_first_teammate && inside_tmux do
            backend_module.enable_pane_border_status(nil, false)
          end

          binary_path = SpawnUtils.get_teammate_command()

          teammate_args =
            [
              "--agent-id #{shell_quote(agent_id)}",
              "--agent-name #{shell_quote(config.name)}",
              "--team-name #{shell_quote(config.team_name)}",
              "--agent-color #{shell_quote(teammate_color)}",
              "--parent-session-id #{shell_quote(Map.get(config, :parent_session_id, ""))}",
              if(Map.get(config, :plan_mode_required, false), do: "--plan-mode-required", else: nil)
            ]
            |> Enum.filter(&(&1 != nil))
            |> Enum.join(" ")

          permission_mode = get_in(context, [:app_state, :tool_permission_context, :mode]) || :default

          inherited_flags =
            SpawnUtils.build_inherited_cli_flags(%{
              plan_mode_required: Map.get(config, :plan_mode_required),
              permission_mode: permission_mode
            })

          # If teammate has a custom model, add/replace --model flag
          inherited_flags =
            if Map.get(config, :model) do
              base =
                inherited_flags
                |> String.split(" ")
                |> Enum.chunk_every(2, 1, [nil])
                |> Enum.reject(fn
                  ["--model", _] -> true
                  _ -> false
                end)
                |> Enum.map(&List.first/1)
                |> Enum.filter(&(&1 != nil))
                |> Enum.join(" ")

              extra = "--model #{shell_quote(config.model)}"
              if base != "", do: "#{base} #{extra}", else: extra
            else
              inherited_flags
            end

          flags_str = if inherited_flags != "", do: " #{inherited_flags}", else: ""
          working_dir = Map.get(config, :cwd, File.cwd!())
          env_str = SpawnUtils.build_inherited_env_vars()

          spawn_command =
            "cd #{shell_quote(working_dir)} && env #{env_str} #{shell_quote(binary_path)} #{teammate_args}#{flags_str}"

          case backend_module.send_command_to_pane(pane_id, spawn_command, !inside_tmux) do
            :ok ->
              track_spawned_teammate(agent_id, pane_id, inside_tmux)
              register_cleanup_if_needed(backend_module)

              # Send initial instructions via mailbox
              TeammateMailbox.write_to_mailbox(
                config.name,
                %{
                  from: "team-lead",
                  text: config.prompt,
                  timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
                },
                config.team_name
              )

              Logger.debug("[PaneBackendExecutor] Spawned teammate #{agent_id} in pane #{pane_id}")
              %{success: true, agent_id: agent_id, pane_id: pane_id}

            {:error, reason} ->
              %{success: false, agent_id: agent_id, error: reason}
          end
      end
    rescue
      e ->
        msg = Exception.message(e)
        Logger.debug("[PaneBackendExecutor] Failed to spawn #{agent_id}: #{msg}")
        %{success: false, agent_id: agent_id, error: msg}
    end
  end

  @doc "Send a message to a pane-based teammate via file-based mailbox."
  @spec send_message(String.t(), map()) :: :ok | {:error, String.t()}
  def send_message(agent_id, message) do
    Logger.debug("[PaneBackendExecutor] send_message() to #{agent_id}: #{String.slice(message.text, 0, 50)}...")

    case parse_agent_id(agent_id) do
      nil ->
        {:error, "Invalid agentId format: #{agent_id}. Expected format: agentName@teamName"}

      {agent_name, team_name} ->
        TeammateMailbox.write_to_mailbox(
          agent_name,
          %{
            text: message.text,
            from: message.from,
            color: Map.get(message, :color),
            timestamp: Map.get(message, :timestamp, DateTime.utc_now() |> DateTime.to_iso8601())
          },
          team_name
        )

        Logger.debug("[PaneBackendExecutor] send_message() completed for #{agent_id}")
        :ok
    end
  end

  @doc "Send a graceful shutdown request to a pane-based teammate via mailbox."
  @spec terminate(String.t(), String.t() | nil) :: boolean()
  def terminate(agent_id, reason \\ nil) do
    Logger.debug("[PaneBackendExecutor] terminate() called for #{agent_id}: #{reason}")

    case parse_agent_id(agent_id) do
      nil ->
        Logger.debug("[PaneBackendExecutor] terminate() failed: invalid agentId format")
        false

      {agent_name, team_name} ->
        shutdown_request = %{
          type: "shutdown_request",
          request_id: "shutdown-#{agent_id}-#{System.system_time(:millisecond)}",
          from: "team-lead",
          reason: reason
        }

        {:ok, json} = Jason.encode(shutdown_request)

        TeammateMailbox.write_to_mailbox(
          agent_name,
          %{from: "team-lead", text: json, timestamp: DateTime.utc_now() |> DateTime.to_iso8601()},
          team_name
        )

        Logger.debug("[PaneBackendExecutor] terminate() sent shutdown request to #{agent_id}")
        true
    end
  end

  @doc "Force-kill a pane-based teammate by killing its pane."
  @spec kill(atom(), String.t()) :: boolean()
  def kill(backend_module, agent_id) do
    Logger.debug("[PaneBackendExecutor] kill() called for #{agent_id}")
    ensure_table()

    case :ets.lookup(@ets_table, {:spawned, agent_id}) do
      [{_, %{pane_id: pane_id, inside_tmux: inside_tmux}}] ->
        use_external = !inside_tmux
        killed = backend_module.kill_pane(pane_id, use_external)

        if killed do
          :ets.delete(@ets_table, {:spawned, agent_id})
          Logger.debug("[PaneBackendExecutor] kill() succeeded for #{agent_id}")
        else
          Logger.debug("[PaneBackendExecutor] kill() failed for #{agent_id}")
        end

        killed

      [] ->
        Logger.debug("[PaneBackendExecutor] kill() failed: teammate #{agent_id} not found in spawned map")
        false
    end
  end

  @doc "Return true if we have a spawn record for the teammate."
  @spec is_active?(String.t()) :: boolean()
  def is_active?(agent_id) do
    Logger.debug("[PaneBackendExecutor] is_active?() called for #{agent_id}")
    ensure_table()
    :ets.lookup(@ets_table, {:spawned, agent_id}) != []
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  defp track_spawned_teammate(agent_id, pane_id, inside_tmux) do
    ensure_table()
    :ets.insert(@ets_table, {{:spawned, agent_id}, %{pane_id: pane_id, inside_tmux: inside_tmux}})
  end

  defp register_cleanup_if_needed(_backend_module) do
    ensure_table()

    case :ets.lookup(@ets_table, :cleanup_registered) do
      [{_, true}] ->
        :ok

      [] ->
        :ets.insert(@ets_table, {:cleanup_registered, true})
        # Real cleanup integration would register with the process exit handler here
        :ok
    end
  end

  defp format_agent_id(name, team_name), do: "#{name}@#{team_name}"

  defp parse_agent_id(agent_id) do
    case String.split(agent_id, "@", parts: 2) do
      [name, team] -> {name, team}
      _ -> nil
    end
  end

  defp shell_quote(str) do
    "'#{String.replace(str, "'", "'\\''")}'"
  end

  defp return(value), do: value

  @doc "Reset executor state. Used in tests."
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
