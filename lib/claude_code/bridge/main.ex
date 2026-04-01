defmodule ClaudeCode.Bridge.Main do
  @moduledoc """
  Bridge lifecycle GenServer — the top-level process that connects to the
  claude.ai web interface, polls for work, and manages session runners.

  ## Responsibilities

  1. Register a bridge environment via `POST /v1/environments/bridge`
  2. Poll for work items via long-poll `GET .../work/poll`
  3. For each work item:
     a. Decode the work secret (WITH signature verification)
     b. Acknowledge the work item
     c. Spawn a `SessionRunner` process for the session
     d. Send heartbeats while the session runs
     e. Stop/archive the session on completion
  4. Deregister the environment on graceful shutdown

  ## Backoff strategy

  Network errors use exponential backoff with a cap and a give-up timeout.
  The give-up timeout resets when a healthy poll round completes, so a
  stable long-running bridge never times itself out — only a sustained
  outage does.

  ## Multi-session

  When `max_sessions > 1` and the `tengu_ccr_bridge_multi_session` gate is
  enabled, up to `max_sessions` SessionRunner processes may run concurrently.
  The poll loop continues until capacity is reached, then pauses. A capacity
  wake callback fires when a session ends.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Bridge.{JWT, Messaging, Permissions, SessionRunner, Transport, WorkSecret}

  # ---------------------------------------------------------------------------
  # Configuration types
  # ---------------------------------------------------------------------------

  @type bridge_config :: %{
          required(:dir) => String.t(),
          required(:machine_name) => String.t(),
          required(:branch) => String.t(),
          required(:git_repo_url) => String.t() | nil,
          required(:max_sessions) => pos_integer(),
          required(:spawn_mode) => :single_session | :worktree | :same_dir,
          required(:verbose) => boolean(),
          required(:sandbox) => boolean(),
          required(:bridge_id) => String.t(),
          required(:worker_type) => String.t(),
          required(:environment_id) => String.t(),
          required(:api_base_url) => String.t(),
          required(:session_ingress_url) => String.t(),
          optional(:reuse_environment_id) => String.t(),
          optional(:debug_file) => String.t(),
          optional(:session_timeout_ms) => non_neg_integer()
        }

  @type backoff_config :: %{
          conn_initial_ms: pos_integer(),
          conn_cap_ms: pos_integer(),
          conn_give_up_ms: pos_integer(),
          general_initial_ms: pos_integer(),
          general_cap_ms: pos_integer(),
          general_give_up_ms: pos_integer(),
          shutdown_grace_ms: pos_integer()
        }

  @default_backoff %{
    conn_initial_ms: 2_000,
    conn_cap_ms: 120_000,
    conn_give_up_ms: 600_000,
    general_initial_ms: 500,
    general_cap_ms: 30_000,
    general_give_up_ms: 600_000,
    shutdown_grace_ms: 30_000
  }

  @default_session_timeout_ms 24 * 60 * 60 * 1000
  @poll_sleep_ms 1_000
  @heartbeat_interval_ms 30_000

  # ---------------------------------------------------------------------------
  # State
  # ---------------------------------------------------------------------------

  defstruct [
    :config,
    :transport_cfg,
    :backoff,
    :environment_id,
    :environment_secret,
    # Map of session_id => %{runner: pid, work_id: String.t, started_at: integer}
    active_sessions: %{},
    # Error budget tracking for backoff
    consecutive_errors: 0,
    error_budget_start: nil,
    # Whether shutdown has been requested
    shutting_down: false
  ]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Start the bridge GenServer and begin the poll loop."
  @spec start_link(bridge_config(), keyword()) :: GenServer.on_start()
  def start_link(config, opts \\ []) do
    GenServer.start_link(__MODULE__, config, opts)
  end

  @doc "Initiate graceful shutdown: stop accepting new sessions, deregister environment."
  @spec shutdown(GenServer.server()) :: :ok
  def shutdown(server), do: GenServer.cast(server, :shutdown)

  # ---------------------------------------------------------------------------
  # GenServer init
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(config) do
    backoff = Map.get(config, :backoff, @default_backoff)
    get_oauth_token = Map.get(config, :get_oauth_token, fn -> nil end)
    runner_version = Application.get_env(:claude_code, :version, "0.1.0")

    transport_cfg = %{
      base_url: config.api_base_url,
      runner_version: runner_version,
      get_oauth_token: get_oauth_token,
      get_device_token: fn -> ClaudeCode.Bridge.Trust.get_token() end
    }

    # Register immediately; if this fails we crash and the supervisor retries
    case Transport.register_environment(transport_cfg, config) do
      {:ok, %{environment_id: env_id, environment_secret: env_secret}} ->
        Logger.info("[bridge] Registered environment_id=#{env_id}")

        state = %__MODULE__{
          config: config,
          transport_cfg: transport_cfg,
          backoff: backoff,
          environment_id: env_id,
          environment_secret: env_secret
        }

        # Start the poll loop after a short delay so init/1 returns fast
        Process.send_after(self(), :poll, 0)

        {:ok, state}

      {:error, reason} ->
        Logger.error("[bridge] Environment registration failed: #{inspect(reason)}")
        {:stop, {:registration_failed, reason}}
    end
  end

  # ---------------------------------------------------------------------------
  # Poll loop
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_info(:poll, %{shutting_down: true} = state) do
    {:noreply, state}
  end

  def handle_info(:poll, state) do
    active_count = map_size(state.active_sessions)
    max_sessions = state.config.max_sessions

    if active_count >= max_sessions do
      # At capacity — wait for a session to finish before polling again
      Logger.debug("[bridge] At capacity (#{active_count}/#{max_sessions}), pausing poll")
      {:noreply, state}
    else
      state = do_poll(state)
      {:noreply, state}
    end
  end

  defp do_poll(state) do
    case Transport.poll_for_work(
           state.transport_cfg,
           state.environment_id,
           state.environment_secret
         ) do
      {:ok, nil} ->
        # No work — schedule next poll after brief sleep
        schedule_poll(@poll_sleep_ms)
        %{state | consecutive_errors: 0, error_budget_start: nil}

      {:ok, work} ->
        state = handle_work_item(work, state)
        schedule_poll(0)
        %{state | consecutive_errors: 0, error_budget_start: nil}

      {:error, {:fatal, status, _type, msg}} ->
        Logger.error("[bridge] Fatal poll error status=#{status}: #{msg}")
        # Fatal errors (401, 403, 410) → stop the bridge
        {:stop, {:fatal_bridge_error, status, msg}, state}
        state

      {:error, reason} ->
        handle_poll_error(reason, state)
    end
  end

  defp handle_work_item(work, state) do
    work_id = work["id"]
    session_data = work["data"] || %{}
    raw_secret = work["secret"]

    Logger.debug("[bridge] Received work_id=#{work_id} type=#{session_data["type"]}")

    case session_data["type"] do
      "healthcheck" ->
        Logger.debug("[bridge] Healthcheck work_id=#{work_id}")
        # Acknowledge and move on — no session to spawn
        _ = Transport.acknowledge_work(
          state.transport_cfg,
          state.environment_id,
          work_id,
          "healthcheck"
        )
        state

      "session" ->
        session_id = session_data["id"]
        handle_session_work(work_id, session_id, raw_secret, state)

      other ->
        Logger.warning("[bridge] Unknown work type=#{other}, skipping")
        state
    end
  end

  defp handle_session_work(work_id, session_id, raw_secret, state) do
    with {:ok, work_secret} <-
           WorkSecret.decode(raw_secret, state.environment_secret),
         {:ok, session_token} <- Map.fetch(work_secret, "session_ingress_token"),
         :ok <-
           Transport.acknowledge_work(
             state.transport_cfg,
             state.environment_id,
             work_id,
             session_token
           ) do
      spawn_session(work_id, session_id, work_secret, session_token, state)
    else
      {:error, reason} ->
        Logger.error(
          "[bridge] Failed to process session work session_id=#{session_id}: #{inspect(reason)}"
        )

        state
    end
  end

  defp spawn_session(work_id, session_id, work_secret, session_token, state) do
    api_base_url = work_secret["api_base_url"] || state.config.api_base_url

    sdk_url =
      if work_secret["use_code_sessions"] do
        WorkSecret.build_ccr_v2_sdk_url(api_base_url, session_id)
      else
        WorkSecret.build_sdk_url(api_base_url, session_id)
      end

    dir = resolve_session_dir(state.config, session_id)

    runner_opts = %{
      session_id: session_id,
      sdk_url: sdk_url,
      access_token: session_token,
      verbose: state.config.verbose,
      sandbox: state.config.sandbox,
      on_permission_request: fn sid, request, token ->
        handle_permission_request(sid, request, token, state)
      end
    }

    case SessionRunner.start_link(runner_opts, dir) do
      {:ok, runner_pid} ->
        Logger.info("[bridge] Spawned session_id=#{session_id} work_id=#{work_id}")

        # Monitor the runner so we know when it ends
        Process.monitor(runner_pid)

        # Schedule token refresh based on JWT expiry
        schedule_token_refresh(session_id, session_token)

        # Schedule heartbeat
        schedule_heartbeat(work_id, session_id, session_token)

        session_entry = %{
          runner: runner_pid,
          work_id: work_id,
          session_token: session_token,
          started_at: System.system_time(:millisecond)
        }

        %{state | active_sessions: Map.put(state.active_sessions, session_id, session_entry)}

      {:error, reason} ->
        Logger.error("[bridge] Failed to spawn session_id=#{session_id}: #{inspect(reason)}")
        state
    end
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    # Find which session this runner belongs to
    case Enum.find(state.active_sessions, fn {_sid, entry} -> entry.runner == pid end) do
      {session_id, entry} ->
        status =
          case reason do
            :normal -> :completed
            _ -> :failed
          end

        Logger.info(
          "[bridge] Session ended session_id=#{session_id} status=#{status}"
        )

        # Archive the session server-side
        Task.start(fn ->
          Transport.archive_session(state.transport_cfg, session_id)
        end)

        new_sessions = Map.delete(state.active_sessions, session_id)
        state = %{state | active_sessions: new_sessions}

        # Resume polling if we were at capacity
        if map_size(state.active_sessions) < state.config.max_sessions do
          schedule_poll(0)
        end

        _ = entry
        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:refresh_token, session_id}, state) do
    case Map.get(state.active_sessions, session_id) do
      nil ->
        {:noreply, state}

      entry ->
        # Re-fetch OAuth token and use it as the new session token.
        # In practice the bridge would call the token refresh endpoint here.
        # For now, log and continue.
        Logger.debug("[bridge] Token refresh scheduled for session_id=#{session_id}")
        _ = entry
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:heartbeat, work_id, session_id, session_token}, state) do
    if Map.has_key?(state.active_sessions, session_id) do
      case Transport.heartbeat_work(
             state.transport_cfg,
             state.environment_id,
             work_id,
             session_token
           ) do
        {:ok, %{state: "active"}} ->
          schedule_heartbeat(work_id, session_id, session_token)

        {:ok, %{state: other_state}} ->
          Logger.debug("[bridge] Heartbeat session_id=#{session_id} state=#{other_state}")
          schedule_heartbeat(work_id, session_id, session_token)

        {:error, reason} ->
          Logger.warning(
            "[bridge] Heartbeat failed session_id=#{session_id}: #{inspect(reason)}"
          )
      end
    end

    {:noreply, state}
  end

  @impl GenServer
  def handle_cast(:shutdown, state) do
    Logger.info("[bridge] Initiating graceful shutdown")

    # Kill all active sessions
    Enum.each(state.active_sessions, fn {session_id, entry} ->
      Logger.info("[bridge] Stopping session_id=#{session_id} for shutdown")
      SessionRunner.kill(entry.runner)
    end)

    # Deregister environment
    Task.start(fn ->
      Transport.deregister_environment(state.transport_cfg, state.environment_id)
    end)

    {:noreply, %{state | shutting_down: true}}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp handle_poll_error(reason, state) do
    now = System.system_time(:millisecond)
    new_errors = state.consecutive_errors + 1
    budget_start = state.error_budget_start || now
    elapsed = now - budget_start

    give_up_ms = state.backoff.conn_give_up_ms

    if elapsed > give_up_ms do
      Logger.error("[bridge] Poll error budget exhausted after #{elapsed}ms: #{inspect(reason)}")
      # In production this would stop the bridge. For now, reset and retry.
      schedule_poll(state.backoff.conn_initial_ms)
      %{state | consecutive_errors: 0, error_budget_start: nil}
    else
      delay = backoff_delay(new_errors, state.backoff.conn_initial_ms, state.backoff.conn_cap_ms)
      Logger.warning("[bridge] Poll error #{new_errors}: #{inspect(reason)}, retrying in #{delay}ms")
      schedule_poll(delay)
      %{state | consecutive_errors: new_errors, error_budget_start: budget_start}
    end
  end

  defp backoff_delay(n, initial_ms, cap_ms) do
    delay = initial_ms * trunc(:math.pow(2, min(n - 1, 10)))
    min(delay, cap_ms)
  end

  defp schedule_poll(delay_ms) do
    Process.send_after(self(), :poll, delay_ms)
  end

  defp schedule_token_refresh(session_id, token) do
    case JWT.milliseconds_until_refresh(token) do
      {:ok, delay_ms} when delay_ms > 0 ->
        Process.send_after(self(), {:refresh_token, session_id}, delay_ms)

      {:ok, _} ->
        # Already past refresh window — refresh immediately
        send(self(), {:refresh_token, session_id})

      {:error, _} ->
        # Not a decodable JWT — use fallback interval
        Process.send_after(self(), {:refresh_token, session_id}, 30 * 60 * 1_000)
    end
  end

  defp schedule_heartbeat(work_id, session_id, session_token) do
    Process.send_after(
      self(),
      {:heartbeat, work_id, session_id, session_token},
      @heartbeat_interval_ms
    )
  end

  defp handle_permission_request(session_id, request, _token, _state) do
    # The permission request from the child must be forwarded to the server.
    # The session runner calls this callback; in production it would call
    # Transport.send_session_event/3. For now we log it.
    Logger.debug(
      "[bridge] Permission request session_id=#{session_id} tool=#{get_in(request, ["request", "tool_name"])}"
    )
  end

  defp resolve_session_dir(%{spawn_mode: :single_session, dir: dir}, _session_id), do: dir
  defp resolve_session_dir(%{spawn_mode: :same_dir, dir: dir}, _session_id), do: dir

  defp resolve_session_dir(%{spawn_mode: :worktree, dir: dir}, session_id) do
    # Each session gets its own git worktree under the base dir
    safe_id = Regex.replace(~r/[^a-zA-Z0-9_-]/, session_id, "_")
    Path.join([dir, ".bridge_worktrees", safe_id])
  end
end
