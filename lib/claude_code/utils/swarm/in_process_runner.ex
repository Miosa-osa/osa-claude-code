defmodule ClaudeCode.Utils.Swarm.InProcessRunner do
  @moduledoc """
  In-process teammate runner.

  Ported from: src/utils/swarm/inProcessRunner.ts

  ## Overview

  This module drives the agent execution loop for in-process teammates.  In
  the TypeScript source it:

  1. Runs inside `runWithTeammateContext()` (AsyncLocalStorage isolation).
  2. Drives `runAgent()` with per-teammate options.
  3. Handles plan-mode approval via the leader's `ToolUseConfirm` dialog or
     file-based mailbox fallback.
  4. Reads incoming messages from the teammate's mailbox and injects them as
     user turns.
  5. Handles graceful shutdown requests from the leader.
  6. Handles autocompaction when context exceeds the threshold.
  7. Reports idle/completed state back to the leader via the mailbox.

  ## Elixir port status

  `inProcessRunner.ts` integrates deeply with the full Claude Code agent
  execution layer (runAgent, plan-mode approval, compaction, Perfetto tracing,
  SDK event queue, AppState).  Porting it fully requires those layers to be
  available first.

  This module contains:

  - The public `start_in_process_teammate/1` entry point (stubbed to log
    and return `:ok`).
  - Type definitions for the configuration struct.
  - All the constants and permission-handling logic as far as it can be
    expressed without the full agent layer.

  Wire `do_run_agent/2` to the real agent execution loop when the agent
  layer is ported.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.LeaderPermissionBridge
  alias ClaudeCode.Utils.Swarm.TeammateMailbox

  @permission_poll_interval_ms 500

  @type teammate_identity :: %{
          required(:agent_id) => String.t(),
          required(:agent_name) => String.t(),
          required(:team_name) => String.t(),
          optional(:color) => String.t() | nil,
          required(:plan_mode_required) => boolean(),
          required(:parent_session_id) => String.t()
        }

  @type start_config :: %{
          required(:identity) => teammate_identity(),
          required(:task_id) => String.t(),
          required(:prompt) => String.t(),
          required(:teammate_context) => map(),
          required(:tool_use_context) => map(),
          required(:abort_controller) => reference() | pid(),
          optional(:model) => String.t() | nil,
          optional(:system_prompt) => String.t() | nil,
          optional(:system_prompt_mode) => atom(),
          optional(:allowed_tools) => [String.t()],
          optional(:allow_permission_prompts) => boolean()
        }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Start the in-process teammate agent loop.

  In this stub implementation, logs the start and simulates the agent
  execution loop.  Replace `do_run_agent/2` with the real integration.
  """
  @spec start_in_process_teammate(start_config()) :: :ok
  def start_in_process_teammate(config) do
    identity = config.identity
    Logger.debug("[InProcessRunner] start_in_process_teammate called for #{identity.agent_id}")

    # Fire-and-forget: run in a spawned process to avoid blocking the caller
    spawn(fn ->
      Logger.debug("[InProcessRunner] Starting agent loop for #{identity.agent_id}")

      try do
        do_run_agent(config, identity)
      rescue
        e ->
          Logger.debug(
            "[InProcessRunner] Agent loop crashed for #{identity.agent_id}: #{Exception.message(e)}"
          )
      end
    end)

    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp do_run_agent(config, identity) do
    # Placeholder: real implementation would:
    # 1. Call runWithTeammateContext(teammateContext, fn -> ... end)
    # 2. Invoke runAgent() with the teammate's tools, model, system prompt
    # 3. Poll the mailbox for incoming messages and permission responses
    # 4. Handle shutdown requests
    # 5. Handle plan-mode approval
    # 6. Handle autocompaction
    # 7. Write idle notification when the agent loop completes

    Logger.debug("[InProcessRunner] Agent loop running for #{identity.agent_id} (placeholder)")

    # Simulate reading prompt from config
    _ = config.prompt

    # Write an idle notification so the leader knows we "completed"
    write_idle_notification(identity)
  end

  defp write_idle_notification(identity) do
    leader_context =
      case LeaderPermissionBridge.get_confirm_queue_fn() do
        nil -> nil
        _ -> "leader"
      end

    _ = leader_context

    # Read the team name from the identity to route the notification
    team_name = identity.team_name

    try do
      TeammateMailbox.write_to_mailbox(
        "team-lead",
        %{
          from: identity.agent_name,
          text: "[IDLE] #{identity.agent_name} completed",
          timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
        },
        team_name
      )
    rescue
      _ -> :ok
    end
  end

  @doc """
  Create the `canUseTool` function for an in-process teammate.

  When the leader's `ToolUseConfirm` bridge is available, routes permission
  requests through it.  Falls back to the file-based mailbox system.

  This is a placeholder — wire to the real permission resolution pipeline
  when the permissions layer is ported.
  """
  @spec create_in_process_can_use_tool(
          teammate_identity(),
          reference() | pid(),
          (non_neg_integer() -> :ok) | nil
        ) :: (any() -> any())
  def create_in_process_can_use_tool(identity, _abort_controller, _on_permission_wait_ms \\ nil) do
    fn _tool, _input, _tool_use_context, _assistant_message, _tool_use_id, _force_decision ->
      Logger.debug("[InProcessRunner] can_use_tool called for #{identity.agent_id} (stub → allow)")
      {:allow, "stub: all tools allowed in placeholder implementation"}
    end
  end

  @doc "Poll the teammate mailbox for permission responses at the given interval."
  @spec poll_mailbox_for_responses(String.t(), String.t()) :: :ok
  def poll_mailbox_for_responses(agent_name, team_name) do
    Logger.debug("[InProcessRunner] Polling mailbox for #{agent_name} in #{team_name}")

    case TeammateMailbox.read_mailbox(agent_name, team_name) do
      {:ok, messages} when is_list(messages) ->
        Enum.each(messages, fn msg ->
          if TeammateMailbox.is_permission_response?(msg) do
            Logger.debug("[InProcessRunner] Processing permission response for #{agent_name}")
            LeaderPermissionBridge.get_permission_context_fn()
          end
        end)

      _ ->
        :ok
    end

    Process.sleep(@permission_poll_interval_ms)
    :ok
  end
end
