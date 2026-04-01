defmodule ClaudeCode.Commands.BridgeKick do
  @moduledoc """
  Bridge-kick command — inject IDE bridge failure states for manual recovery testing.

  Ported from: src/commands/bridge-kick.ts

  Ant-only command that injects synthetic bridge failure states so that
  recovery paths can be exercised manually without waiting for production
  failures.  It delegates all mutation to a "bridge debug handle" that is
  registered by the Remote Control layer when `USER_TYPE=ant`.

  ## Subcommands

      /bridge-kick close <code>
        Fire `ws_closed` with the given WebSocket close code (e.g. 1002, 1006).

      /bridge-kick poll <status> [type]
        Schedule the next poll to throw `BridgeFatalError(status, type)`.
        Defaults: status=404 → errorType=not_found_error,
                  other    → errorType=authentication_error.

      /bridge-kick poll transient
        Schedule the next poll to throw an axios-style transient rejection
        (5xx / network error).

      /bridge-kick register fail [N]
        Schedule the next N `registerBridgeEnvironment` calls to transient-fail
        (default N=1).

      /bridge-kick register fatal
        Schedule the next `registerBridgeEnvironment` to 403 (terminal).

      /bridge-kick reconnect-session fail
        Schedule the next 2 `POST /bridge/reconnect` calls to 404, causing
        Strategy 1 to fall through to Strategy 2.

      /bridge-kick heartbeat <status>
        Schedule the next heartbeat to throw `BridgeFatalError(status)`.
        Defaults to 401 if no status is given.

      /bridge-kick reconnect
        Call `reconnectEnvironmentWithSession()` directly (same as SIGUSR2).

      /bridge-kick status
        Print the current bridge state description.

  ## Usage workflow

  1. Connect Remote Control (`USER_TYPE=ant`).
  2. Run a subcommand to queue a fault.
  3. `tail -f debug.log` and watch `[bridge:repl]` / `[bridge:debug]` lines
     for the recovery reaction.

  ## Composite failure sequences

  The failure modes in BigQuery data are typically *chains* of events.  Queue
  faults before firing the trigger:

      # ws_closed → register transient-blip → teardown?
      /bridge-kick register fail 2
      /bridge-kick close 1002

      # Dead gate: poll 404/not_found_error → does onEnvironmentLost fire?
      /bridge-kick poll 404

  ## Availability

  * Only enabled when `USER_TYPE=ant`.
  * `supports_non_interactive?` is `false`.
  """

  @behaviour ClaudeCode.Commands.Command

  @usage """
  /bridge-kick <subcommand>
    close <code>              fire ws_closed with the given code (e.g. 1002)
    poll <status> [type]      next poll throws BridgeFatalError(status, type)
    poll transient            next poll throws axios-style rejection (5xx/net)
    register fail [N]         next N registers transient-fail (default 1)
    register fatal            next register 403s (terminal)
    reconnect-session fail    next POST /bridge/reconnect fails
    heartbeat <status>        next heartbeat throws BridgeFatalError(status)
    reconnect                 call reconnectEnvironmentWithSession directly
    status                    print bridge state\
  """

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/bridge-kick"

  @impl true
  def description, do: "Inject bridge failure states for manual recovery testing"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    handle = Map.get(context, :bridge_debug_handle)

    if is_nil(handle) do
      {:ok,
       "No bridge debug handle registered. " <>
         "Remote Control must be connected (USER_TYPE=ant)."}
    else
      parts =
        (args || "")
        |> String.trim()
        |> String.split(~r/\s+/, trim: true)

      dispatch(parts, handle)
    end
  end

  # ── Availability ─────────────────────────────────────────────────────────

  @doc "Returns `true` only for internal Anthropic employees (`USER_TYPE=ant`)."
  @spec enabled?() :: boolean()
  def enabled?, do: System.get_env("USER_TYPE") == "ant"

  @doc "Hidden from help output at all times."
  @spec hidden?() :: boolean()
  def hidden?, do: true

  @doc "Does not support non-interactive (pipe / headless) mode."
  @spec supports_non_interactive?() :: boolean()
  def supports_non_interactive?, do: false

  # ── Subcommand dispatch ───────────────────────────────────────────────────

  defp dispatch(["close", code_str | _], handle) do
    case Integer.parse(code_str) do
      {code, ""} ->
        fire_close(handle, code)
        {:ok, "Fired transport close(#{code}). Watch debug.log for [bridge:repl] recovery."}

      _ ->
        {:ok, "close: need a numeric code\n#{@usage}"}
    end
  end

  defp dispatch(["poll", "transient" | _], handle) do
    inject_fault(handle, %{
      method: "pollForWork",
      kind: :transient,
      status: 503,
      count: 1
    })

    wake_poll_loop(handle)

    {:ok, "Next poll will throw a transient (axios rejection). Poll loop woken."}
  end

  defp dispatch(["poll", status_str | rest], handle) do
    case Integer.parse(status_str) do
      {status, ""} ->
        error_type =
          case rest do
            [t | _] -> t
            [] -> if(status == 404, do: "not_found_error", else: "authentication_error")
          end

        inject_fault(handle, %{
          method: "pollForWork",
          kind: :fatal,
          status: status,
          error_type: error_type,
          count: 1
        })

        wake_poll_loop(handle)

        {:ok,
         "Next poll will throw BridgeFatalError(#{status}, #{error_type}). Poll loop woken."}

      _ ->
        {:ok, "poll: need 'transient' or a status code\n#{@usage}"}
    end
  end

  defp dispatch(["poll" | _], _handle) do
    {:ok, "poll: need 'transient' or a status code\n#{@usage}"}
  end

  defp dispatch(["register", "fatal" | _], handle) do
    inject_fault(handle, %{
      method: "registerBridgeEnvironment",
      kind: :fatal,
      status: 403,
      error_type: "permission_error",
      count: 1
    })

    {:ok, "Next registerBridgeEnvironment will 403. Trigger with close/reconnect."}
  end

  defp dispatch(["register", "fail" | rest], handle) do
    n =
      case rest do
        [n_str | _] ->
          case Integer.parse(n_str) do
            {n, ""} when n > 0 -> n
            _ -> 1
          end

        [] ->
          1
      end

    inject_fault(handle, %{
      method: "registerBridgeEnvironment",
      kind: :transient,
      status: 503,
      count: n
    })

    {:ok, "Next #{n} registerBridgeEnvironment call(s) will transient-fail. Trigger with close/reconnect."}
  end

  defp dispatch(["register" | _], _handle) do
    {:ok, "register: expected 'fail [N]' or 'fatal'\n#{@usage}"}
  end

  defp dispatch(["reconnect-session", "fail" | _], handle) do
    inject_fault(handle, %{
      method: "reconnectSession",
      kind: :fatal,
      status: 404,
      error_type: "not_found_error",
      count: 2
    })

    {:ok,
     "Next 2 POST /bridge/reconnect calls will 404. " <>
       "doReconnect Strategy 1 falls through to Strategy 2."}
  end

  defp dispatch(["reconnect-session" | _], _handle) do
    {:ok, "reconnect-session: expected 'fail'\n#{@usage}"}
  end

  defp dispatch(["heartbeat" | rest], handle) do
    status =
      case rest do
        [s_str | _] ->
          case Integer.parse(s_str) do
            {s, ""} -> s
            _ -> 401
          end

        [] ->
          401
      end

    error_type = if status == 401, do: "authentication_error", else: "not_found_error"

    inject_fault(handle, %{
      method: "heartbeatWork",
      kind: :fatal,
      status: status,
      error_type: error_type,
      count: 1
    })

    {:ok, "Next heartbeat will #{status}. Watch for onHeartbeatFatal → work-state teardown."}
  end

  defp dispatch(["reconnect" | _], handle) do
    force_reconnect(handle)
    {:ok, "Called reconnectEnvironmentWithSession(). Watch debug.log."}
  end

  defp dispatch(["status" | _], handle) do
    {:ok, describe(handle)}
  end

  defp dispatch(_, _handle) do
    {:ok, @usage}
  end

  # ── Bridge debug handle delegation ───────────────────────────────────────
  #
  # The bridge debug handle is an opaque reference stored in `context` by the
  # Remote Control layer.  The following helpers delegate to it via the
  # standard callback mechanism, falling back gracefully when the handle does
  # not implement a particular operation.

  defp fire_close(handle, code) do
    call_handle(handle, :fire_close, [code])
  end

  defp inject_fault(handle, fault) do
    call_handle(handle, :inject_fault, [fault])
  end

  defp wake_poll_loop(handle) do
    call_handle(handle, :wake_poll_loop, [])
  end

  defp force_reconnect(handle) do
    call_handle(handle, :force_reconnect, [])
  end

  defp describe(handle) do
    case call_handle(handle, :describe, []) do
      str when is_binary(str) -> str
      _ -> "(bridge state unavailable)"
    end
  end

  defp call_handle(handle, fun, args) when is_pid(handle) do
    try do
      GenServer.call(handle, {fun, args}, 5_000)
    catch
      :exit, _ -> :ok
    end
  end

  defp call_handle(handle, fun, args) when is_function(handle) do
    handle.(fun, args)
  end

  defp call_handle(_handle, _fun, _args), do: :ok
end
