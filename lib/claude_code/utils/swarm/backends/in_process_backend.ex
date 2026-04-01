defmodule ClaudeCode.Utils.Swarm.Backends.InProcessBackend do
  @moduledoc """
  In-process teammate executor.

  Ported from: src/utils/swarm/backends/InProcessBackend.ts

  ## Overview

  Implements the `TeammateExecutor` interface for in-process teammates.
  Unlike pane-based backends (tmux/iTerm2), in-process teammates run in the
  same BEAM process with isolated context (achieved via process dictionary /
  `Registry` in the Elixir port rather than `AsyncLocalStorage`).

  ## Capabilities

  - `spawn/1` — creates an in-process teammate task and starts the agent loop.
  - `send_message/2` — writes a message to the teammate's file-based mailbox.
  - `terminate/2` — sends a graceful shutdown request via the mailbox.
  - `kill/1` — forcibly aborts the teammate's `Task`.
  - `is_active?/1` — checks if the teammate task is still running.

  ## Context

  Before calling `spawn/1`, callers must supply a `context` map containing at
  minimum `:get_app_state` and `:set_app_state` callbacks.  This mirrors the
  `setContext(context: ToolUseContext)` call in the TypeScript source.

  ## Note on full implementation

  The in-process runner (`inProcessRunner.ts`) is a large file that integrates
  directly with the agent execution loop, plan-mode approval, permission
  poller, compaction, and Perfetto tracing.  In this Elixir port those
  integrations are stubbed out with calls to
  `ClaudeCode.Utils.Swarm.SpawnInProcess`.  Wire the real agent loop
  integration when porting the agent execution layer.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.SpawnInProcess
  alias ClaudeCode.Utils.Swarm.TeammateMailbox

  @type agent_id :: String.t()
  @type teammate_message :: %{
          required(:text) => String.t(),
          required(:from) => String.t(),
          optional(:color) => String.t() | nil,
          optional(:timestamp) => String.t() | nil
        }

  @type spawn_config :: %{
          required(:name) => String.t(),
          required(:team_name) => String.t(),
          required(:prompt) => String.t(),
          optional(:color) => String.t() | nil,
          optional(:plan_mode_required) => boolean(),
          optional(:model) => String.t() | nil,
          optional(:system_prompt) => String.t() | nil,
          optional(:permissions) => [String.t()],
          optional(:allow_permission_prompts) => boolean()
        }

  @type spawn_result :: %{
          required(:success) => boolean(),
          required(:agent_id) => agent_id(),
          optional(:task_pid) => pid() | nil,
          optional(:error) => String.t()
        }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc "Return `:in_process`."
  def type, do: :in_process

  @doc "Return `true` — in-process backend has no external dependencies."
  @spec is_available?() :: boolean()
  def is_available?, do: true

  @doc """
  Spawn an in-process teammate.

  Delegates to `ClaudeCode.Utils.Swarm.SpawnInProcess.spawn_in_process_teammate/2`.
  The agent execution loop is then started via `InProcessRunner.start_in_process_teammate/1`
  (stubbed in this port).
  """
  @spec spawn(spawn_config(), map()) :: spawn_result()
  def spawn(config, context) do
    Logger.debug("[InProcessBackend] spawn() called for #{config.name}")

    unless context do
      Logger.debug("[InProcessBackend] spawn() called without context for #{config.name}")

      return(%{
        success: false,
        agent_id: "#{config.name}@#{config.team_name}",
        error: "InProcessBackend not initialized. Provide context before spawn()."
      })
    end

    result =
      SpawnInProcess.spawn_in_process_teammate(
        %{
          name: config.name,
          team_name: config.team_name,
          prompt: config.prompt,
          color: Map.get(config, :color),
          plan_mode_required: Map.get(config, :plan_mode_required, false),
          model: Map.get(config, :model)
        },
        context
      )

    if result.success do
      Logger.debug("[InProcessBackend] Started agent execution for #{result.agent_id}")
    end

    %{
      success: result.success,
      agent_id: result.agent_id,
      task_pid: Map.get(result, :task_pid),
      error: Map.get(result, :error)
    }
  end

  @doc """
  Send a message to an in-process teammate via the file-based mailbox.
  """
  @spec send_message(agent_id(), teammate_message()) :: :ok | {:error, String.t()}
  def send_message(agent_id, message) do
    Logger.debug("[InProcessBackend] send_message() to #{agent_id}: #{String.slice(message.text, 0, 50)}...")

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

        Logger.debug("[InProcessBackend] send_message() completed for #{agent_id}")
        :ok
    end
  end

  @doc """
  Gracefully terminate an in-process teammate by sending a shutdown request
  via the mailbox.
  """
  @spec terminate(agent_id(), String.t() | nil) :: boolean()
  def terminate(agent_id, reason \\ nil) do
    Logger.debug("[InProcessBackend] terminate() called for #{agent_id}: #{reason}")

    case parse_agent_id(agent_id) do
      nil ->
        Logger.debug("[InProcessBackend] terminate() failed: invalid agentId format")
        false

      {agent_name, team_name} ->
        request_id = "shutdown-#{agent_id}-#{System.system_time(:millisecond)}"

        shutdown_request = %{
          type: "shutdown_request",
          request_id: request_id,
          from: "team-lead",
          reason: reason
        }

        case Jason.encode(shutdown_request) do
          {:ok, json} ->
            TeammateMailbox.write_to_mailbox(
              agent_name,
              %{from: "team-lead", text: json, timestamp: DateTime.utc_now() |> DateTime.to_iso8601()},
              team_name
            )

            Logger.debug("[InProcessBackend] terminate() sent shutdown request to #{agent_id}")
            true

          {:error, _} ->
            false
        end
    end
  end

  @doc """
  Force-kill an in-process teammate immediately.

  Aborts the teammate's `Task` and updates its state to `:killed`.
  """
  @spec kill(agent_id()) :: boolean()
  def kill(agent_id) do
    Logger.debug("[InProcessBackend] kill() called for #{agent_id}")
    result = SpawnInProcess.kill_in_process_teammate_by_agent_id(agent_id)
    Logger.debug("[InProcessBackend] kill() #{if result, do: "succeeded", else: "failed"} for #{agent_id}")
    result
  end

  @doc """
  Return true if the in-process teammate task is still running and not aborted.
  """
  @spec is_active?(agent_id()) :: boolean()
  def is_active?(agent_id) do
    Logger.debug("[InProcessBackend] is_active?() called for #{agent_id}")
    SpawnInProcess.is_teammate_active?(agent_id)
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  defp parse_agent_id(agent_id) do
    case String.split(agent_id, "@", parts: 2) do
      [name, team] -> {name, team}
      _ -> nil
    end
  end

  defp return(value), do: value
end
