defmodule ClaudeCode.Hooks.PermissionHooks do
  @moduledoc """
  Tool permission hooks and handlers.

  Ports the following TypeScript hooks:
  - useCanUseTool.tsx — main tool permission gate (checks mode, rules, asks user)
  - toolPermission/PermissionContext.ts — permission resolution context
  - toolPermission/permissionLogging.ts — analytics + OTel permission event logging
  - toolPermission/handlers/coordinatorHandler.ts — coordinator worker permission flow
  - toolPermission/handlers/interactiveHandler.ts — interactive (user-facing) permission flow
  - toolPermission/handlers/swarmWorkerHandler.ts — swarm worker permission forwarding
  - useSwarmPermissionPoller.ts — polls leader mailbox for swarm permission responses
  - useInboxPoller.ts — polls inbox for permission updates from leader/other agents

  In Elixir:
  - Permission decisions are handled synchronously via function calls on the
    `ClaudeCode.Permissions` module (GenServer not needed for pure logic)
  - Swarm permission forwarding uses `ClaudeCode.Utils.Swarm.PermissionSync`
  - Permission state (always-allow, always-deny rules) lives in AppState
  - PubSub used to notify the UI when permission prompts arrive or are resolved
  """

  require Logger

  alias ClaudeCode.State.Store

  @pubsub ClaudeCode.PubSub
  @swarm_poll_interval_ms 500

  # ---------------------------------------------------------------------------
  # Permission types
  # ---------------------------------------------------------------------------

  @type permission_mode ::
          :default | :plan | :accept_edits | :bypass_permissions | :dont_ask

  @type permission_decision ::
          {:allow, source :: atom()}
          | {:deny, reason :: String.t()}
          | {:ask, prompt_data :: map()}

  @type permission_approval_source ::
          :always_allow_rules
          | :accept_edits_mode
          | :bypass_permissions
          | :permanent_allow
          | :session_allow
          | :classifier_auto_approval
          | :user_accepted

  @type permission_rejection_source ::
          :dont_ask_mode
          | :always_deny_rules
          | :plan_mode
          | :permanent_deny
          | :user_rejected

  # ---------------------------------------------------------------------------
  # useCanUseTool — main permission gate
  # ---------------------------------------------------------------------------

  @doc """
  Checks whether a tool can be used in the current permission context.

  Returns a `permission_decision()`:
  - `{:allow, source}` — tool use approved
  - `{:deny, reason}` — tool use denied
  - `{:ask, prompt_data}` — needs user confirmation

  Replaces: useCanUseTool.tsx
  """
  @spec can_use_tool(
          tool_name :: String.t(),
          input :: map(),
          permission_context :: map(),
          session_id :: String.t()
        ) :: permission_decision()
  def can_use_tool(tool_name, input, permission_context, session_id) do
    mode = Map.get(permission_context, :mode, :default)

    cond do
      mode == :bypass_permissions ->
        {:allow, :bypass_permissions}

      mode == :dont_ask ->
        {:deny, "Permission prompts disabled (--dangerously-skip-permissions)"}

      mode == :plan and write_tool?(tool_name) ->
        {:deny, "Tool #{tool_name} is not available in plan mode (read-only)"}

      matches_always_allow?(tool_name, input, permission_context) ->
        {:allow, :always_allow_rules}

      matches_always_deny?(tool_name, input, permission_context) ->
        {:deny, "Tool #{tool_name} is blocked by always-deny rules"}

      mode == :accept_edits and edit_tool?(tool_name) ->
        {:allow, :accept_edits_mode}

      true ->
        # Fall through to interactive or swarm permission request
        build_permission_ask(tool_name, input, session_id)
    end
  end

  # ---------------------------------------------------------------------------
  # Coordinator permission handler
  # ---------------------------------------------------------------------------

  @doc """
  Handles permission resolution for a coordinator worker. Checks classifier
  auto-approval first, then falls through to interactive.

  Returns `{:resolved, decision}` or `:fallthrough` (ask user interactively).

  Replaces: coordinatorHandler.ts / handleCoordinatorPermission()
  """
  @spec handle_coordinator_permission(opts :: map()) ::
          {:resolved, permission_decision()} | :fallthrough
  def handle_coordinator_permission(opts) do
    tool_name = opts[:tool_name]
    input = opts[:input]

    # Check hook-based auto-approval first
    case run_permission_hooks(tool_name, input) do
      {:allow, source} ->
        {:resolved, {:allow, source}}

      {:deny, reason} ->
        {:resolved, {:deny, reason}}

      :no_decision ->
        # No automated decision — let caller show interactive dialog
        :fallthrough
    end
  end

  # ---------------------------------------------------------------------------
  # Swarm worker permission handler
  # ---------------------------------------------------------------------------

  @doc """
  Forwards a permission request to the team leader when running as a swarm
  worker. Stores the callback reference so the poller can resolve it.

  Returns `{:ok, request_id}` or `{:error, reason}`.

  Replaces: swarmWorkerHandler.ts / handleSwarmWorkerPermission()
  """
  @spec handle_swarm_worker_permission(
          session_id :: String.t(),
          tool_name :: String.t(),
          description :: String.t(),
          input :: map()
        ) :: {:ok, String.t()} | {:error, term()}
  def handle_swarm_worker_permission(session_id, tool_name, description, input) do
    request_id = generate_request_id()

    request = %{
      id: request_id,
      session_id: session_id,
      tool_name: tool_name,
      description: description,
      input: input,
      created_at: System.system_time(:millisecond)
    }

    case ClaudeCode.Utils.Swarm.PermissionSync.create_permission_request(request) do
      :ok ->
        Logger.debug("Swarm permission request created", request_id: request_id, tool: tool_name)
        {:ok, request_id}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # useSwarmPermissionPoller — poll for swarm worker responses
  # ---------------------------------------------------------------------------

  @doc """
  Schedules the next swarm permission poll.

  Replaces: useInterval in useSwarmPermissionPoller.ts
  """
  @spec schedule_swarm_permission_poll() :: reference()
  def schedule_swarm_permission_poll do
    Process.send_after(self(), :swarm_permission_poll, @swarm_poll_interval_ms)
  end

  @doc """
  Polls for swarm permission responses and processes any that have arrived.

  Returns a list of `{request_id, decision}` tuples for resolved requests.

  Replaces: polling body in useSwarmPermissionPoller.ts
  """
  @spec poll_swarm_permission_responses(
          agent_name :: String.t(),
          team_name :: String.t()
        ) :: [{String.t(), permission_decision()}]
  def poll_swarm_permission_responses(agent_name, team_name) do
    case ClaudeCode.Utils.Swarm.PermissionSync.poll_for_responses(agent_name, team_name) do
      [] ->
        []

      responses ->
        Enum.map(responses, fn response ->
          decision = parse_permission_response(response)
          ClaudeCode.Utils.Swarm.PermissionSync.remove_worker_response(response.id)
          {response.id, decision}
        end)
    end
  end

  # ---------------------------------------------------------------------------
  # useInboxPoller — poll team leader inbox for permission updates
  # ---------------------------------------------------------------------------

  @inbox_poll_interval_ms 1_000

  @doc """
  Schedules the next inbox poll.

  Replaces: useInterval from useInboxPoller.ts
  """
  @spec schedule_inbox_poll() :: reference()
  def schedule_inbox_poll do
    Process.send_after(self(), :inbox_poll, @inbox_poll_interval_ms)
  end

  @doc """
  Polls the session inbox and processes any pending permission updates
  or messages from teammate agents.

  Returns `{:ok, processed_count}`.

  Replaces: useInboxPoller.ts
  """
  @spec process_inbox(session_id :: String.t()) :: {:ok, non_neg_integer()}
  def process_inbox(session_id) do
    updates = ClaudeCode.Utils.InboxManager.poll_inbox(session_id)
    processed = Enum.count(updates)

    Enum.each(updates, fn update ->
      apply_inbox_update(session_id, update)
    end)

    {:ok, processed}
  end

  # ---------------------------------------------------------------------------
  # Permission logging — permissionLogging.ts
  # ---------------------------------------------------------------------------

  @doc """
  Logs a permission decision to analytics.

  Replaces: logPermissionDecision() from permissionLogging.ts
  """
  @spec log_permission_decision(
          tool :: map(),
          decision :: :accept | :reject,
          source :: atom(),
          context :: map()
        ) :: :ok
  def log_permission_decision(tool, decision, source, context) do
    event_name =
      case decision do
        :accept -> "tengu_permission_approved"
        :reject -> "tengu_permission_rejected"
      end

    metadata = %{
      tool_name: sanitize_tool_name(tool.name),
      source: source,
      session_id: context[:session_id]
    }

    Logger.debug("Permission decision", Map.merge(metadata, %{decision: decision}))
    ClaudeCode.Services.Analytics.log_event(event_name, metadata)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp write_tool?(tool_name) do
    tool_name in ~w[Write Edit NotebookEdit MultiEdit Bash]
  end

  defp edit_tool?(tool_name) do
    tool_name in ~w[Write Edit NotebookEdit MultiEdit]
  end

  defp matches_always_allow?(tool_name, input, context) do
    rules = get_in(context, [:always_allow_rules]) || %{}
    tool_rules = Map.get(rules, tool_name, [])
    Enum.any?(tool_rules, fn rule -> rule_matches?(rule, tool_name, input) end)
  end

  defp matches_always_deny?(tool_name, input, context) do
    rules = get_in(context, [:always_deny_rules]) || %{}
    tool_rules = Map.get(rules, tool_name, [])
    Enum.any?(tool_rules, fn rule -> rule_matches?(rule, tool_name, input) end)
  end

  defp rule_matches?("*", _tool_name, _input), do: true
  defp rule_matches?(pattern, tool_name, input) do
    # Simple glob-style matching for tool permission rules
    case input do
      %{"command" => cmd} when is_binary(cmd) ->
        String.contains?(cmd, pattern) or tool_name == pattern

      _ ->
        tool_name == pattern
    end
  end

  defp build_permission_ask(tool_name, input, session_id) do
    {:ask,
     %{
       tool_name: tool_name,
       input: input,
       session_id: session_id,
       request_id: generate_request_id()
     }}
  end

  defp run_permission_hooks(tool_name, input) do
    case ClaudeCode.Utils.Hooks.execute_permission_hooks(tool_name, input) do
      {:allow, source} -> {:allow, source}
      {:deny, reason} -> {:deny, reason}
      _ -> :no_decision
    end
  end

  defp parse_permission_response(%{decision: "allow", updates: updates}) do
    {:allow, {:swarm_leader, updates}}
  end

  defp parse_permission_response(%{decision: "deny", reason: reason}) do
    {:deny, reason || "Denied by team leader"}
  end

  defp parse_permission_response(_), do: {:deny, "Unknown swarm response format"}

  defp generate_request_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  defp sanitize_tool_name(name) do
    # Remove path info from tool names for analytics
    name
    |> String.replace(~r/[\/\\].*$/, "")
    |> String.slice(0, 50)
  end

  defp apply_inbox_update(session_id, %{type: "permission_update"} = update) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      "session:#{session_id}:permissions",
      {:permission_update, update}
    )
  end

  defp apply_inbox_update(session_id, %{type: "message"} = update) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      "session:#{session_id}",
      {:inbox_message, update}
    )
  end

  defp apply_inbox_update(_session_id, _update), do: :ok
end
