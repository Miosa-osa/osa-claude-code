defmodule ClaudeCode.Bridge.ReplBridge do
  @moduledoc """
  Bootstrap-free core: env registration → session creation → poll loop →
  ingress transport → teardown.

  Ported from: src/bridge/replBridge.ts

  Reads nothing from bootstrap state or session storage — all context comes
  from params. Caller (`InitReplBridge`) has already passed entitlement gates
  and gathered git/auth/title.

  Returns `{:ok, handle}` on success, `{:ok, nil}` on registration or
  session-creation failure.

  ## Handle operations
  - `write_messages/2`              — filter and forward Message[] to the transport
  - `write_sdk_messages/2`          — forward pre-converted SDKMessage[] (daemon path)
  - `send_control_request/2`        — forward a control_request event
  - `send_control_response/2`       — forward a control_response event
  - `send_control_cancel_request/2` — forward a control_cancel_request event
  - `send_result/1`                 — send the session result frame
  - `teardown/1`                    — graceful shutdown: stopWork + archive + deregister

  ## Poll loop
  - Runs in a background Task
  - At-capacity: heartbeat-only, interruptible by `CapacityWake`
  - Exponential backoff on errors (2s–60s), give-up after 15 min
  - 404 → `onEnvironmentLost` → reconnect-in-place or fresh session
  """

  require Logger

  alias ClaudeCode.Bridge.{
    API,
    CapacityWake,
    Debug,
    DebugUtils,
    FlushGate,
    Messaging,
    Pointer,
    ReplBridgeTransport,
    SessionIdCompat,
    WorkSecret
  }

  alias ClaudeCode.Bridge.PollConfig

  @poll_error_initial_delay_ms 2_000
  @poll_error_max_delay_ms 60_000
  @poll_error_give_up_ms 15 * 60 * 1_000
  @max_environment_recreations 3

  @type bridge_state :: :ready | :connected | :reconnecting | :failed

  @type handle :: %{
          bridge_session_id: String.t(),
          environment_id: String.t(),
          session_ingress_url: String.t(),
          write_messages: ([map()] -> :ok),
          write_sdk_messages: ([map()] -> :ok),
          send_control_request: (map() -> :ok),
          send_control_response: (map() -> :ok),
          send_control_cancel_request: (String.t() -> :ok),
          send_result: (() -> :ok),
          teardown: (() -> :ok),
          get_sse_sequence_num: (() -> non_neg_integer())
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Initialize the env-based bridge core.

  All params must be provided — no bootstrap state reads happen here.

  Returns `{:ok, handle}` on success, `{:ok, nil}` on failure.
  """
  @spec init_bridge_core(map()) :: {:ok, handle() | nil} | {:error, term()}
  def init_bridge_core(params) do
    %{
      dir: dir,
      machine_name: machine_name,
      branch: branch,
      git_repo_url: git_repo_url,
      title: title,
      base_url: base_url,
      session_ingress_url: session_ingress_url,
      worker_type: worker_type,
      get_access_token: get_access_token
    } = params

    create_session = Map.get(params, :create_session)
    archive_session = Map.get(params, :archive_session)
    get_current_title = Map.get(params, :get_current_title, fn -> title end)
    to_sdk_messages = Map.get(params, :to_sdk_messages, fn _msgs -> raise "BridgeCoreParams.to_sdk_messages not provided" end)
    on_auth_401 = Map.get(params, :on_auth_401)
    get_poll_interval_config = Map.get(params, :get_poll_interval_config, &PollConfig.default/0)
    initial_history_cap = Map.get(params, :initial_history_cap, 200)
    initial_messages = Map.get(params, :initial_messages, [])
    previously_flushed_uuids = Map.get(params, :previously_flushed_uuids)
    on_inbound_message = Map.get(params, :on_inbound_message)
    on_permission_response = Map.get(params, :on_permission_response)
    on_interrupt = Map.get(params, :on_interrupt)
    on_set_model = Map.get(params, :on_set_model)
    on_set_max_thinking_tokens = Map.get(params, :on_set_max_thinking_tokens)
    on_set_permission_mode = Map.get(params, :on_set_permission_mode)
    on_state_change = Map.get(params, :on_state_change)
    on_user_message = Map.get(params, :on_user_message)
    perpetual = Map.get(params, :perpetual, false)
    initial_sse_sequence_num = Map.get(params, :initial_sse_sequence_num, 0)

    # Read crash-recovery pointer for perpetual mode
    raw_prior = if perpetual, do: Pointer.read_bridge_pointer(dir), else: nil
    prior = if raw_prior && raw_prior[:source] == "repl", do: raw_prior, else: nil

    Logger.debug(
      "[bridge:repl] initBridgeCore starting (initialMessages=#{length(initial_messages)}#{if prior, do: " perpetual prior=env:#{prior[:environment_id]}", else: ""})"
    )

    # 5. Register bridge environment
    bridge_id = generate_uuid()
    environment_id_seed = generate_uuid()

    raw_api = API.create_bridge_api_client(%{
      base_url: base_url,
      get_access_token: get_access_token,
      on_auth_401: on_auth_401,
      get_trusted_device_token: &ClaudeCode.Bridge.Trust.get_trusted_device_token/0
    })

    # Ant-only: wrap for fault injection
    api = if System.get_env("USER_TYPE") == "ant" do
      Debug.wrap_api_for_fault_injection(raw_api)
    else
      raw_api
    end

    bridge_config = %{
      dir: dir,
      machine_name: machine_name,
      branch: branch,
      git_repo_url: git_repo_url,
      max_sessions: 1,
      spawn_mode: :single_session,
      verbose: false,
      sandbox: false,
      bridge_id: bridge_id,
      worker_type: worker_type,
      environment_id: environment_id_seed,
      reuse_environment_id: prior && prior[:environment_id],
      api_base_url: base_url,
      session_ingress_url: session_ingress_url
    }

    case register_environment(api, bridge_config, prior, dir) do
      {:error, reason} ->
        DebugUtils.log_bridge_skip(
          "registration_failed",
          "[bridge:repl] Environment registration failed: #{inspect(reason)}"
        )

        if on_state_change, do: on_state_change.(:failed, inspect(reason))
        {:ok, nil}

      {:ok, environment_id, environment_secret} ->
        Logger.debug("[bridge:repl] Environment registered: #{environment_id}")

        # Perpetual: try to reconnect in place
        reused_prior_session =
          if prior do
            try_reconnect_in_place(api, environment_id, prior[:environment_id], prior[:session_id])
          else
            false
          end

        if prior && !reused_prior_session do
          Pointer.clear_bridge_pointer(dir)
        end

        # 6. Create or reuse session
        {current_session_result, previously_flushed_uuids} =
          if reused_prior_session && prior do
            session_id = prior[:session_id]
            Logger.debug("[bridge:repl] Perpetual session reused: #{session_id}")

            # Mark initial messages as previously flushed
            new_uuids =
              if initial_messages != [] && previously_flushed_uuids do
                Enum.reduce(initial_messages, previously_flushed_uuids, fn msg, acc ->
                  MapSet.put(acc, msg["uuid"])
                end)
              else
                previously_flushed_uuids
              end

            {{:ok, session_id}, new_uuids}
          else
            case create_session.(%{
                   environment_id: environment_id,
                   title: title,
                   git_repo_url: git_repo_url,
                   branch: branch
                 }) do
              {:ok, session_id} when is_binary(session_id) ->
                {{:ok, session_id}, previously_flushed_uuids}

              {:error, _} = err ->
                {err, previously_flushed_uuids}

              nil ->
                {{:error, :session_create_failed}, previously_flushed_uuids}
            end
          end

        case current_session_result do
          {:error, _} ->
            Logger.debug("[bridge:repl] Session creation failed, deregistering environment")
            api[:deregister_environment].(environment_id)
            if on_state_change, do: on_state_change.(:failed, "Session creation failed")
            {:ok, nil}

          {:ok, initial_session_id} ->
            # Write crash-recovery pointer
            Pointer.write_bridge_pointer(dir, %{
              session_id: initial_session_id,
              environment_id: environment_id,
              source: "repl"
            })

            Logger.debug("[bridge:repl] Session created: #{initial_session_id}")

            build_bridge_handle(
              api, bridge_config, initial_session_id, environment_id, environment_secret,
              dir, base_url, session_ingress_url, git_repo_url, branch, worker_type,
              get_access_token, create_session, archive_session, get_current_title,
              to_sdk_messages, on_auth_401, get_poll_interval_config, initial_history_cap,
              initial_messages, previously_flushed_uuids, on_inbound_message, on_permission_response,
              on_interrupt, on_set_model, on_set_max_thinking_tokens, on_set_permission_mode,
              on_state_change, on_user_message, perpetual, initial_sse_sequence_num, reused_prior_session
            )
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: build the live bridge handle
  # ---------------------------------------------------------------------------

  defp build_bridge_handle(
         api, bridge_config, initial_session_id, environment_id, environment_secret,
         dir, base_url, session_ingress_url, git_repo_url, branch, _worker_type,
         get_access_token, create_session, archive_session, get_current_title,
         to_sdk_messages, _on_auth_401, get_poll_interval_config, initial_history_cap,
         initial_messages, previously_flushed_uuids, on_inbound_message, on_permission_response,
         on_interrupt, on_set_model, on_set_max_thinking_tokens, on_set_permission_mode,
         on_state_change, on_user_message, perpetual, initial_sse_sequence_num, reused_prior_session
       ) do
    # Mutable bridge state backed by an Agent
    {:ok, state} =
      Agent.start_link(fn ->
        initial_uuid_set = Enum.reduce(initial_messages, MapSet.new(), fn msg, acc ->
          MapSet.put(acc, msg["uuid"])
        end)

        recent_posted =
          Messaging.new_bounded_uuid_set(2000)
          |> then(fn s ->
            Enum.reduce(initial_messages, s, fn msg, acc ->
              Messaging.bounded_uuid_set_add(acc, msg["uuid"])
            end)
          end)

        %{
          current_session_id: initial_session_id,
          environment_id: environment_id,
          environment_secret: environment_secret,
          bridge_config: bridge_config,
          transport: nil,
          v2_generation: 0,
          last_transport_sequence_num: if(reused_prior_session, do: initial_sse_sequence_num, else: 0),
          current_work_id: nil,
          current_ingress_token: nil,
          flush_gate: FlushGate.new(),
          user_message_callback_done: is_nil(on_user_message),
          environment_recreations: 0,
          teardown_started: false,
          recently_posted_uuids: recent_posted,
          recent_inbound_uuids: Messaging.new_bounded_uuid_set(2000),
          initial_message_uuids: initial_uuid_set,
          previously_flushed_uuids: previously_flushed_uuids
        }
      end)

    # Capacity wake for poll loop
    capacity_wake = CapacityWake.create()

    # Start poll loop
    poll_task =
      Task.start(fn ->
        run_poll_loop(%{
          api: api,
          state: state,
          dir: dir,
          base_url: base_url,
          session_ingress_url: session_ingress_url,
          git_repo_url: git_repo_url,
          branch: branch,
          get_access_token: get_access_token,
          create_session: create_session,
          archive_session: archive_session,
          get_current_title: get_current_title,
          to_sdk_messages: to_sdk_messages,
          get_poll_interval_config: get_poll_interval_config,
          initial_history_cap: initial_history_cap,
          initial_messages: initial_messages,
          on_inbound_message: on_inbound_message,
          on_permission_response: on_permission_response,
          on_interrupt: on_interrupt,
          on_set_model: on_set_model,
          on_set_max_thinking_tokens: on_set_max_thinking_tokens,
          on_set_permission_mode: on_set_permission_mode,
          on_state_change: on_state_change,
          on_user_message: on_user_message,
          perpetual: perpetual,
          capacity_wake: capacity_wake
        })
      end)

    # Register cleanup
    cleanup_ref = ClaudeCode.CleanupRegistry.register_cleanup(fn ->
      do_teardown(state, api, dir, archive_session, on_state_change, perpetual, capacity_wake)
    end)

    Logger.debug(
      "[bridge:repl] Ready: env=#{environment_id} session=#{initial_session_id}"
    )

    if on_state_change, do: on_state_change.(:ready, nil)

    # Return the handle
    {:ok, %{
      bridge_session_id_fn: fn -> Agent.get(state, & &1.current_session_id) end,
      environment_id_fn: fn -> Agent.get(state, & &1.environment_id) end,
      get_sse_sequence_num: fn ->
        s = Agent.get(state, & &1)
        live_seq = if s.transport, do: s.transport[:get_last_sequence_num].(), else: 0
        max(s.last_transport_sequence_num, live_seq)
      end,
      session_ingress_url: session_ingress_url,
      write_messages: fn messages ->
        handle_write_messages(state, messages, to_sdk_messages, on_user_message)
      end,
      write_sdk_messages: fn messages ->
        handle_write_sdk_messages(state, messages)
      end,
      send_control_request: fn request ->
        handle_send_control_request(state, request)
      end,
      send_control_response: fn response ->
        handle_send_control_response(state, response)
      end,
      send_control_cancel_request: fn request_id ->
        handle_send_control_cancel_request(state, request_id)
      end,
      send_result: fn ->
        handle_send_result(state)
      end,
      teardown: fn ->
        ClaudeCode.CleanupRegistry.unregister_cleanup(cleanup_ref)
        do_teardown(state, api, dir, archive_session, on_state_change, perpetual, capacity_wake)
      end
    }}
  end

  # ---------------------------------------------------------------------------
  # Private: poll loop
  # ---------------------------------------------------------------------------

  defp run_poll_loop(ctx) do
    %{api: api, state: state, capacity_wake: capacity_wake} = ctx

    s = Agent.get(state, & &1)
    Logger.debug("[bridge:repl] Starting work poll loop for env=#{s.environment_id}")

    loop_state = %{
      consecutive_errors: 0,
      first_error_time: nil,
      last_poll_error_time: nil,
      env_recreations: 0,
      suspension_detected: false
    }

    run_poll_iteration(ctx, loop_state, capacity_wake)
  end

  defp run_poll_iteration(ctx, loop_state, capacity_wake) do
    %{api: api, state: state} = ctx
    s = Agent.get(state, & &1)

    # Check if aborted (teardown)
    if s.teardown_started do
      Logger.debug("[bridge:repl] Work poll loop ended (teardown) env=#{s.environment_id}")
    else
      env_id = s.environment_id
      env_secret = s.environment_secret
      poll_config = ctx.get_poll_interval_config.()

      case api[:poll_for_work].(env_id, env_secret, poll_config.reclaim_older_than_ms) do
        {:ok, nil} ->
          # No work — check capacity
          loop_state = %{loop_state | consecutive_errors: 0, first_error_time: nil}
          handle_no_work(ctx, loop_state, capacity_wake, poll_config)

        {:ok, work} ->
          # Reset error tracking on successful poll
          loop_state =
            if loop_state.consecutive_errors > 0 do
              Logger.debug(
                "[bridge:repl] Poll recovered after #{loop_state.consecutive_errors} consecutive error(s)"
              )

              if ctx.on_state_change, do: ctx.on_state_change.(:ready, nil)
              %{loop_state | consecutive_errors: 0, first_error_time: nil, last_poll_error_time: nil, env_recreations: 0}
            else
              %{loop_state | env_recreations: 0}
            end

          handle_work_received(ctx, loop_state, capacity_wake, work, poll_config)

        {:error, {:fatal, 404}} when loop_state.env_recreations < @max_environment_recreations ->
          handle_environment_lost(ctx, loop_state, capacity_wake)

        {:error, {:fatal, _status} = err} ->
          handle_fatal_poll_error(ctx, err, loop_state)

        {:error, reason} ->
          handle_poll_error(ctx, loop_state, capacity_wake, reason)
      end
    end
  end

  defp handle_no_work(ctx, loop_state, capacity_wake, poll_config) do
    %{state: state} = ctx
    s = Agent.get(state, & &1)

    is_at_capacity = s.transport != nil
    skip_at_capacity = loop_state.suspension_detected
    loop_state = %{loop_state | suspension_detected: false}

    if is_at_capacity && !skip_at_capacity do
      at_cap_ms = poll_config.poll_interval_ms_at_capacity

      if at_cap_ms > 0 do
        # At-capacity sleep — interruptible by capacity wake
        sleep_start = System.system_time(:millisecond)

        CapacityWake.sleep_until_wake_or_timeout(capacity_wake, at_cap_ms)

        overrun = System.system_time(:millisecond) - sleep_start - at_cap_ms

        loop_state =
          if overrun > 60_000 do
            Logger.debug(
              "[bridge:repl] At-capacity sleep overran by #{round(overrun / 1_000)}s — suspension detected"
            )

            %{loop_state | suspension_detected: true}
          else
            loop_state
          end

        run_poll_iteration(ctx, loop_state, capacity_wake)
      else
        # No at-capacity polling: just wait for capacity to free up
        CapacityWake.sleep_until_wake_or_timeout(capacity_wake, :infinity)
        run_poll_iteration(ctx, loop_state, capacity_wake)
      end
    else
      # Not at capacity: poll at regular interval
      Process.sleep(poll_config.poll_interval_ms_not_at_capacity)
      run_poll_iteration(ctx, loop_state, capacity_wake)
    end
  end

  defp handle_work_received(ctx, loop_state, capacity_wake, work, _poll_config) do
    %{api: api, state: state} = ctx
    s = Agent.get(state, & &1)
    env_id = s.environment_id

    # Decode work secret
    case WorkSecret.decode_work_secret(work["secret"]) do
      {:error, reason} ->
        Logger.debug("[bridge:repl] Failed to decode work secret: #{inspect(reason)}")
        api[:stop_work].(env_id, work["id"], false)
        run_poll_iteration(ctx, loop_state, capacity_wake)

      {:ok, secret} ->
        # Acknowledge work
        Logger.debug("[bridge:repl] Acknowledging workId=#{work["id"]}")
        api[:acknowledge_work].(env_id, work["id"], secret["session_ingress_token"])

        case work["data"]["type"] do
          "healthcheck" ->
            Logger.debug("[bridge:repl] Healthcheck received")
            run_poll_iteration(ctx, loop_state, capacity_wake)

          "session" ->
            work_session_id = work["data"]["id"]

            # Validate session ID
            case API.validate_bridge_id(work_session_id, "session_id") do
              :ok ->
                on_work_received(ctx, work_session_id, secret["session_ingress_token"], work["id"], secret["use_code_sessions"] == true)
                run_poll_iteration(ctx, loop_state, capacity_wake)

              {:error, _} ->
                Logger.debug("[bridge:repl] Invalid session_id in work: #{work_session_id}")
                run_poll_iteration(ctx, loop_state, capacity_wake)
            end

          _ ->
            run_poll_iteration(ctx, loop_state, capacity_wake)
        end
    end
  end

  defp on_work_received(ctx, work_session_id, ingress_token, work_id, server_use_ccr_v2) do
    %{state: state, session_ingress_url: session_ingress_url, base_url: base_url} = ctx
    s = Agent.get(state, & &1)

    # Refresh crash-recovery pointer mtime
    Task.start(fn ->
      Pointer.write_bridge_pointer(ctx.dir, %{
        session_id: s.current_session_id,
        environment_id: s.environment_id,
        source: "repl"
      })
    end)

    # Reject foreign session IDs
    unless WorkSecret.same_session_id?(work_session_id, s.current_session_id) do
      Logger.debug(
        "[bridge:repl] Rejecting foreign session: expected=#{s.current_session_id} got=#{work_session_id}"
      )
      :skip
    else
      Agent.update(state, fn st ->
        %{st | current_work_id: work_id, current_ingress_token: ingress_token}
      end)

      use_ccr_v2 = server_use_ccr_v2 || System.get_env("CLAUDE_BRIDGE_USE_CCR_V2") in ["1", "true"]

      # Get OAuth token for v1 path
      v1_oauth_token =
        if not use_ccr_v2 do
          case ctx.get_access_token.() do
            nil ->
              Logger.debug("[bridge:repl] No OAuth token available for session ingress, skipping work")
              :no_token

            token -> token
          end
        else
          nil
        end

      if v1_oauth_token == :no_token do
        :skip
      else
        # Close previous transport
        s2 = Agent.get(state, & &1)
        if s2.transport do
          old_transport = s2.transport
          old_seq = old_transport[:get_last_sequence_num].()

          Agent.update(state, fn st ->
            new_last_seq = max(st.last_transport_sequence_num, old_seq)
            %{st | transport: nil, last_transport_sequence_num: new_last_seq}
          end)

          old_transport[:close].()
        end

        # Deactivate flush gate (preserve pending msgs for new transport)
        Agent.update(state, fn st ->
          %{st | flush_gate: FlushGate.deactivate(st.flush_gate)}
        end)

        # Bump v2 generation counter
        Agent.update(state, fn st -> %{st | v2_generation: st.v2_generation + 1} end)

        s3 = Agent.get(state, & &1)
        this_gen = s3.v2_generation
        last_seq = s3.last_transport_sequence_num

        if use_ccr_v2 do
          # v2 path: async transport creation
          session_url = WorkSecret.build_ccr_v2_sdk_url(base_url, work_session_id)

          Logger.debug("[bridge:repl] CCR v2: sessionUrl=#{session_url} session=#{work_session_id} gen=#{this_gen}")

          Task.start(fn ->
            case ReplBridgeTransport.create_v2_repl_transport(
                   session_url: session_url,
                   ingress_token: ingress_token,
                   session_id: work_session_id,
                   initial_sequence_num: last_seq
                 ) do
              {:ok, new_transport} ->
                s4 = Agent.get(state, & &1)

                if s4.teardown_started do
                  # Teardown fired during registerWorker — don't install
                  new_transport[:close].()
                else
                  if this_gen != s4.v2_generation do
                    Logger.debug("[bridge:repl] CCR v2: discarding stale handshake gen=#{this_gen} current=#{s4.v2_generation}")
                    new_transport[:close].()
                  else
                    wire_transport(ctx, new_transport, work_session_id, ingress_token, use_ccr_v2)
                  end
                end

              {:error, reason} ->
                Logger.error("[bridge:repl] CCR v2: createV2ReplTransport failed: #{inspect(reason)}")
                s4 = Agent.get(state, & &1)

                if this_gen == s4.v2_generation do
                  # Release the work item for re-dispatch
                  s5 = Agent.get(state, & &1)
                  if s5.current_work_id do
                    ctx.api[:stop_work].(s5.environment_id, s5.current_work_id, false)
                    Agent.update(state, fn st -> %{st | current_work_id: nil, current_ingress_token: nil} end)
                  end

                  CapacityWake.wake(ctx.capacity_wake)
                end
            end
          end)
        else
          # v1 path: synchronous HybridTransport creation
          ws_url = WorkSecret.build_sdk_url(session_ingress_url, work_session_id)
          Logger.debug("[bridge:repl] Ingress URL: #{ws_url}")
          Logger.debug("[bridge:repl] Creating HybridTransport: session=#{work_session_id}")

          case create_v1_transport(ws_url, work_session_id, v1_oauth_token, ctx.get_access_token) do
            {:ok, new_transport} ->
              wire_transport(ctx, new_transport, work_session_id, ingress_token, use_ccr_v2)

            {:error, reason} ->
              Logger.error("[bridge:repl] Failed to create v1 transport: #{inspect(reason)}")
          end
        end
      end
    end
  end

  defp create_v1_transport(ws_url, work_session_id, oauth_token, get_access_token) do
    # Create a HybridTransport (WebSocket reads + POST writes)
    case ClaudeCode.Bridge.HybridTransport.start_link(%{
           ws_url: ws_url,
           auth_headers: %{
             "authorization" => "Bearer #{oauth_token}",
             "anthropic-version" => "2023-06-01"
           },
           session_id: work_session_id,
           get_refresh_headers: fn ->
             case get_access_token.() do
               nil -> %{"anthropic-version" => "2023-06-01"}
               token -> %{"authorization" => "Bearer #{token}", "anthropic-version" => "2023-06-01"}
             end
           end,
           max_consecutive_failures: 50
         }) do
      {:ok, pid} ->
        {:ok, ReplBridgeTransport.create_v1_repl_transport(pid)}

      {:error, _} = err ->
        err
    end
  end

  defp wire_transport(ctx, new_transport, work_session_id, _ingress_token, use_ccr_v2) do
    %{state: state} = ctx
    Agent.update(state, fn st -> %{st | transport: new_transport} end)

    initial_flush_done_ref = {:ok, agent} = Agent.start_link(fn -> false end)
    initial_flush_done_agent = elem({:ok, agent}, 1)

    new_transport[:set_on_connect].(fn ->
      s = Agent.get(state, & &1)
      if s.transport != new_transport do
        # Stale connect — transport was replaced
        :skip
      else
        Logger.debug("[bridge:repl] Ingress transport connected")

        # Update OAuth token for v1 on reconnect
        unless use_ccr_v2 do
          case ctx.get_access_token.() do
            nil -> :ok
            fresh_token ->
              ClaudeCode.SessionIngressAuth.update_session_ingress_auth_token(fresh_token)
          end
        end

        Agent.update(state, fn st -> %{st | teardown_started: false} end)

        initial_flush_done = Agent.get(initial_flush_done_agent, & &1)

        if not initial_flush_done and ctx.initial_messages != [] do
          Agent.update(initial_flush_done_agent, fn _ -> true end)

          # Flush initial messages
          eligible =
            Enum.filter(ctx.initial_messages, fn m ->
              s2 = Agent.get(state, & &1)
              Messaging.eligible_bridge_message?(m) &&
                not (s2.previously_flushed_uuids && MapSet.member?(s2.previously_flushed_uuids, m["uuid"]))
            end)

          capped =
            if ctx.initial_history_cap > 0 and length(eligible) > ctx.initial_history_cap do
              Enum.take(eligible, -ctx.initial_history_cap)
            else
              eligible
            end

          if length(capped) < length(eligible) do
            Logger.debug("[bridge:repl] Capped initial flush: #{length(eligible)} -> #{length(capped)} (cap=#{ctx.initial_history_cap})")
          end

          sdk_messages = ctx.to_sdk_messages.(capped)

          if sdk_messages != [] do
            Logger.debug("[bridge:repl] Flushing #{length(sdk_messages)} initial message(s) via transport")
            events = Enum.map(sdk_messages, fn msg ->
              s2 = Agent.get(state, & &1)
              Map.put(msg, "session_id", s2.current_session_id)
            end)

            flush_transport = new_transport

            Task.start(fn ->
              flush_transport[:write_batch].(events)
              # Guard: transport replaced during flush?
              s2 = Agent.get(state, & &1)
              if s2.transport == flush_transport do
                drain_flush_gate(state, ctx.to_sdk_messages)
                if ctx.on_state_change, do: ctx.on_state_change.(:connected, nil)
              end
            end)
          else
            drain_flush_gate(state, ctx.to_sdk_messages)
            if ctx.on_state_change, do: ctx.on_state_change.(:connected, nil)
          end
        else
          s2 = Agent.get(state, & &1)
          unless s2.flush_gate.active do
            if ctx.on_state_change, do: ctx.on_state_change.(:connected, nil)
          end
        end
      end
    end)

    new_transport[:set_on_data].(fn data ->
      s = Agent.get(state, & &1)

      Messaging.handle_ingress_message(
        data,
        s.recently_posted_uuids,
        s.recent_inbound_uuids,
        ctx.on_inbound_message,
        ctx.on_permission_response,
        fn req ->
          Messaging.handle_server_control_request(req, %{
            transport: s.transport,
            session_id: s.current_session_id,
            on_interrupt: ctx.on_interrupt,
            on_set_model: ctx.on_set_model,
            on_set_max_thinking_tokens: ctx.on_set_max_thinking_tokens,
            on_set_permission_mode: ctx.on_set_permission_mode
          })
        end
      )
    end)

    new_transport[:set_on_close].(fn close_code ->
      s = Agent.get(state, & &1)
      if s.transport != new_transport do
        # Stale close
        :skip
      else
        handle_transport_permanent_close(ctx, close_code)
      end
    end)

    # Start flush gate if we have initial messages
    if ctx.initial_messages != [] and not Agent.get(initial_flush_done_agent, & &1) do
      Agent.update(state, fn st ->
        %{st | flush_gate: FlushGate.start(st.flush_gate)}
      end)
    end

    new_transport[:connect].()
  end

  defp handle_transport_permanent_close(ctx, close_code) do
    %{state: state, capacity_wake: capacity_wake} = ctx
    Logger.debug("[bridge:repl] Transport permanently closed: code=#{close_code}")

    s = Agent.get(state, & &1)
    if s.transport do
      closed_seq = s.transport[:get_last_sequence_num].()
      Agent.update(state, fn st ->
        %{st |
          transport: nil,
          last_transport_sequence_num: max(st.last_transport_sequence_num, closed_seq)
        }
      end)
    end

    CapacityWake.wake(capacity_wake)

    # Drop flush gate
    Agent.update(state, fn st ->
      %{st | flush_gate: FlushGate.drop(st.flush_gate)}
    end)

    if close_code == 1000 do
      # Clean close — session ended normally
      if ctx.on_state_change, do: ctx.on_state_change.(:failed, "session ended")
      Agent.update(state, fn st -> %{st | teardown_started: true} end)
    else
      if ctx.on_state_change, do: ctx.on_state_change.(:reconnecting, "Remote Control connection lost (code #{close_code})")
      Logger.debug("[bridge:repl] Transport reconnect budget exhausted (code=#{close_code}), attempting env reconnect")

      Task.start(fn ->
        case reconnect_environment_with_session(ctx) do
          true -> :ok
          false ->
            s2 = Agent.get(state, & &1)
            unless s2.teardown_started do
              Logger.debug("[bridge:repl] reconnectEnvironmentWithSession resolved false — tearing down")
              if ctx.on_state_change, do: ctx.on_state_change.(:failed, "reconnection failed")
              do_teardown(state, ctx.api, ctx.dir, ctx.archive_session, ctx.on_state_change, ctx.perpetual, capacity_wake)
            end
        end
      end)
    end
  end

  defp handle_environment_lost(ctx, loop_state, capacity_wake) do
    %{state: state} = ctx
    new_recreations = loop_state.env_recreations + 1

    if new_recreations > @max_environment_recreations do
      Logger.debug("[bridge:repl] Environment re-registration limit reached (#{@max_environment_recreations}), giving up")
      if ctx.on_state_change, do: ctx.on_state_change.(:failed, "Environment deleted and re-registration limit reached")
      do_teardown(state, ctx.api, ctx.dir, ctx.archive_session, ctx.on_state_change, ctx.perpetual, capacity_wake)
    else
      Logger.debug("[bridge:repl] Environment deleted, attempting re-registration (attempt #{new_recreations}/#{@max_environment_recreations})")
      if ctx.on_state_change, do: ctx.on_state_change.(:reconnecting, "environment lost, recreating session")

      loop_state = %{loop_state | env_recreations: new_recreations}

      case reconnect_environment_with_session(ctx) do
        true ->
          s = Agent.get(state, & &1)
          if ctx.on_state_change, do: ctx.on_state_change.(:ready, nil)
          Logger.debug("[bridge:repl] Re-registered environment: #{s.environment_id}")
          run_poll_iteration(ctx, %{loop_state | consecutive_errors: 0, first_error_time: nil}, capacity_wake)

        false ->
          s = Agent.get(state, & &1)
          unless s.teardown_started do
            if ctx.on_state_change, do: ctx.on_state_change.(:failed, "Environment deleted and re-registration failed")
          end
      end
    end
  end

  defp handle_fatal_poll_error(ctx, {:fatal, status} = _err, loop_state) do
    %{state: state} = ctx
    Logger.debug("[bridge:repl] Fatal poll error: status=#{status}")

    unless status == 403 do
      if ctx.on_state_change, do: ctx.on_state_change.(:failed, "Fatal poll error: HTTP #{status}")
    end

    do_teardown(state, ctx.api, ctx.dir, ctx.archive_session, ctx.on_state_change, ctx.perpetual, ctx.capacity_wake)
  end

  defp handle_poll_error(ctx, loop_state, capacity_wake, reason) do
    %{state: state} = ctx
    now = System.system_time(:millisecond)

    # Sleep detection: large gap since last error
    loop_state =
      if loop_state.last_poll_error_time &&
           now - loop_state.last_poll_error_time > @poll_error_max_delay_ms * 2 do
        Logger.debug("[bridge:repl] Detected system sleep, resetting poll error budget")
        %{loop_state | consecutive_errors: 0, first_error_time: nil}
      else
        loop_state
      end

    loop_state = %{loop_state |
      last_poll_error_time: now,
      consecutive_errors: loop_state.consecutive_errors + 1,
      first_error_time: loop_state.first_error_time || now
    }

    elapsed = now - loop_state.first_error_time

    Logger.debug("[bridge:repl] Poll error (attempt #{loop_state.consecutive_errors}, elapsed #{round(elapsed / 1_000)}s): #{inspect(reason)}")

    if loop_state.consecutive_errors == 1 do
      if ctx.on_state_change, do: ctx.on_state_change.(:reconnecting, inspect(reason))
    end

    if elapsed >= @poll_error_give_up_ms do
      Logger.debug("[bridge:repl] Poll failures exceeded #{@poll_error_give_up_ms / 1_000}s (#{loop_state.consecutive_errors} errors), giving up")
      if ctx.on_state_change, do: ctx.on_state_change.(:failed, "connection to server lost")
    else
      # Exponential backoff
      backoff = min(
        @poll_error_initial_delay_ms * round(:math.pow(2, loop_state.consecutive_errors - 1)),
        @poll_error_max_delay_ms
      )

      Process.sleep(backoff)
      run_poll_iteration(ctx, loop_state, capacity_wake)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: environment reconnection
  # ---------------------------------------------------------------------------

  defp reconnect_environment_with_session(ctx) do
    %{state: state, api: api} = ctx
    s = Agent.get(state, & &1)

    # Bump v2 generation to invalidate any in-flight handshakes
    Agent.update(state, fn st -> %{st | v2_generation: st.v2_generation + 1, environment_recreations: st.environment_recreations + 1} end)

    s2 = Agent.get(state, & &1)

    if s2.environment_recreations > @max_environment_recreations do
      Logger.debug("[bridge:repl] Environment reconnect limit reached (#{@max_environment_recreations}), giving up")
      false
    else
      # Close stale transport
      if s2.transport do
        seq = s2.transport[:get_last_sequence_num].()
        Agent.update(state, fn st ->
          %{st |
            transport: nil,
            last_transport_sequence_num: max(st.last_transport_sequence_num, seq)
          }
        end)
        s2.transport[:close].()
      end

      CapacityWake.wake(ctx.capacity_wake)

      # Drop flush gate
      Agent.update(state, fn st ->
        %{st | flush_gate: FlushGate.drop(st.flush_gate)}
      end)

      # Release current work item
      s3 = Agent.get(state, & &1)
      if s3.current_work_id do
        api[:stop_work].(s3.environment_id, s3.current_work_id, false)
        Agent.update(state, fn st -> %{st | current_work_id: nil, current_ingress_token: nil} end)
      end

      s4 = Agent.get(state, & &1)
      if s4.teardown_started do
        Logger.debug("[bridge:repl] Reconnect aborted by teardown")
        false
      else
        # Strategy 1: idempotent re-register with the server-issued env ID
        requested_env_id = s4.environment_id
        bridge_config = %{s4.bridge_config | reuse_environment_id: requested_env_id}

        case api[:register_bridge_environment].(bridge_config) do
          {:ok, %{"environment_id" => new_env_id, "environment_secret" => new_secret}} ->
            Agent.update(state, fn st ->
              %{st |
                environment_id: new_env_id,
                environment_secret: new_secret,
                bridge_config: %{st.bridge_config | reuse_environment_id: nil}
              }
            end)

            Logger.debug("[bridge:repl] Re-registered: requested=#{requested_env_id} got=#{new_env_id}")

            s5 = Agent.get(state, & &1)
            if s5.teardown_started do
              api[:deregister_environment].(new_env_id)
              false
            else
              # Check if poll loop recovered during registration
              if s5.transport != nil do
                Logger.debug("[bridge:repl] Poll loop recovered during registration — deferring")
                Agent.update(state, fn st -> %{st | environment_recreations: 0} end)
                true
              else
                # Strategy 1: reconnect in place
                if try_reconnect_in_place(api, new_env_id, requested_env_id, s5.current_session_id) do
                  Agent.update(state, fn st -> %{st | environment_recreations: 0} end)
                  true
                else
                  # Strategy 2: fresh session
                  perform_fresh_session_reconnect(ctx, state, api, requested_env_id, new_env_id, new_secret)
                end
              end
            end

          {:error, reason} ->
            Logger.debug("[bridge:repl] Environment re-registration failed: #{inspect(reason)}")
            false
        end
      end
    end
  end

  defp perform_fresh_session_reconnect(ctx, state, api, _requested_env_id, new_env_id, _new_secret) do
    s = Agent.get(state, & &1)

    # Archive the old session
    if ctx.archive_session, do: ctx.archive_session.(s.current_session_id)

    s2 = Agent.get(state, & &1)
    if s2.teardown_started do
      api[:deregister_environment].(new_env_id)
      false
    else
      current_title = ctx.get_current_title.()

      case ctx.create_session.(%{
             environment_id: new_env_id,
             title: current_title,
             git_repo_url: ctx.git_repo_url,
             branch: ctx.branch
           }) do
        {:ok, new_session_id} ->
          s3 = Agent.get(state, & &1)
          if s3.teardown_started do
            if ctx.archive_session, do: ctx.archive_session.(new_session_id)
            false
          else
            # Update session state (reset seq num, clear inbound UUID dedup)
            Agent.update(state, fn st ->
              %{st |
                current_session_id: new_session_id,
                last_transport_sequence_num: 0,
                recent_inbound_uuids: Messaging.new_bounded_uuid_set(2000),
                user_message_callback_done: is_nil(ctx.on_user_message),
                environment_recreations: 0
              }
            end)

            Logger.debug("[bridge:repl] Re-created session: #{new_session_id}")

            # Update crash-recovery pointer
            Task.start(fn ->
              Pointer.write_bridge_pointer(ctx.dir, %{
                session_id: new_session_id,
                environment_id: new_env_id,
                source: "repl"
              })
            end)

            # Clear flushed UUIDs for the new session
            Agent.update(state, fn st ->
              new_uuids = if st.previously_flushed_uuids, do: MapSet.new(), else: nil
              %{st | previously_flushed_uuids: new_uuids}
            end)

            true
          end

        _ ->
          Logger.debug("[bridge:repl] Session creation failed during reconnection")
          false
      end
    end
  end

  defp try_reconnect_in_place(api, current_env_id, requested_env_id, session_id) do
    if current_env_id != requested_env_id do
      Logger.debug("[bridge:repl] Env mismatch (requested #{requested_env_id}, got #{current_env_id}) — cannot reconnect in place")
      false
    else
      infra_id = SessionIdCompat.to_infra_session_id(session_id)
      candidates = if infra_id == session_id, do: [session_id], else: [session_id, infra_id]

      Enum.any?(candidates, fn id ->
        case api[:reconnect_session].(current_env_id, id) do
          :ok ->
            Logger.debug("[bridge:repl] Reconnected session #{id} in place on env #{current_env_id}")
            true

          {:error, reason} ->
            Logger.debug("[bridge:repl] reconnectSession(#{id}) failed: #{inspect(reason)}")
            false
        end
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: drain flush gate
  # ---------------------------------------------------------------------------

  defp drain_flush_gate(state, to_sdk_messages) do
    s = Agent.get(state, & &1)
    {msgs, new_gate} = FlushGate.end_flush(s.flush_gate)
    Agent.update(state, &%{&1 | flush_gate: new_gate})

    if msgs != [] do
      transport = s.transport

      if is_nil(transport) do
        Logger.debug("[bridge:repl] Cannot drain #{length(msgs)} pending message(s): no transport")
      else
        new_recent =
          Enum.reduce(msgs, s.recently_posted_uuids, fn msg, acc ->
            Messaging.bounded_uuid_set_add(acc, msg["uuid"])
          end)

        Agent.update(state, &%{&1 | recently_posted_uuids: new_recent})

        sdk_msgs = to_sdk_messages.(msgs)
        s2 = Agent.get(state, & &1)
        events = Enum.map(sdk_msgs, &Map.put(&1, "session_id", s2.current_session_id))

        Logger.debug("[bridge:repl] Drained #{length(msgs)} pending message(s) after flush")
        transport[:write_batch].(events)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: handle operations
  # ---------------------------------------------------------------------------

  defp handle_write_messages(state, messages, to_sdk_messages, on_user_message) do
    s = Agent.get(state, & &1)

    filtered =
      Enum.filter(messages, fn m ->
        Messaging.eligible_bridge_message?(m) and
          not MapSet.member?(s.initial_message_uuids, m["uuid"]) and
          not Messaging.bounded_uuid_set_member?(s.recently_posted_uuids, m["uuid"])
      end)

    if filtered != [] do
      # Fire onUserMessage for title derivation
      unless s.user_message_callback_done do
        done =
          Enum.reduce_while(filtered, false, fn m, _acc ->
            case Messaging.extract_title_text(m) do
              nil -> {:cont, false}
              text ->
                if on_user_message && on_user_message.(text, s.current_session_id) do
                  {:halt, true}
                else
                  {:cont, false}
                end
            end
          end)

        if done do
          Agent.update(state, &%{&1 | user_message_callback_done: true})
        end
      end

      s2 = Agent.get(state, & &1)

      if FlushGate.active?(s2.flush_gate) do
        Logger.debug("[bridge:repl] Queued #{length(filtered)} message(s) during initial flush")
        Agent.update(state, fn st ->
          %{st | flush_gate: FlushGate.enqueue(st.flush_gate, filtered)}
        end)
      else
        case s2.transport do
          nil ->
            types = Enum.map_join(filtered, ",", & &1["type"])
            Logger.warning("[bridge:repl] Transport not configured, dropping #{length(filtered)} message(s) [#{types}]")

          transport ->
            new_recent = Enum.reduce(filtered, s2.recently_posted_uuids, fn msg, acc ->
              Messaging.bounded_uuid_set_add(acc, msg["uuid"])
            end)
            Agent.update(state, &%{&1 | recently_posted_uuids: new_recent})

            Logger.debug("[bridge:repl] Sending #{length(filtered)} message(s) via transport")
            sdk_msgs = to_sdk_messages.(filtered)
            s3 = Agent.get(state, & &1)
            events = Enum.map(sdk_msgs, &Map.put(&1, "session_id", s3.current_session_id))
            transport[:write_batch].(events)
        end
      end
    end

    :ok
  end

  defp handle_write_sdk_messages(state, messages) do
    s = Agent.get(state, & &1)

    filtered = Enum.filter(messages, fn m ->
      is_nil(m["uuid"]) or not Messaging.bounded_uuid_set_member?(s.recently_posted_uuids, m["uuid"])
    end)

    if filtered != [] do
      case s.transport do
        nil ->
          Logger.warning("[bridge:repl] Transport not configured, dropping #{length(filtered)} SDK message(s)")

        transport ->
          new_recent = Enum.reduce(filtered, s.recently_posted_uuids, fn msg, acc ->
            if msg["uuid"], do: Messaging.bounded_uuid_set_add(acc, msg["uuid"]), else: acc
          end)
          Agent.update(state, &%{&1 | recently_posted_uuids: new_recent})
          s2 = Agent.get(state, & &1)
          events = Enum.map(filtered, &Map.put(&1, "session_id", s2.current_session_id))
          transport[:write_batch].(events)
      end
    end

    :ok
  end

  defp handle_send_control_request(state, request) do
    s = Agent.get(state, & &1)

    case s.transport do
      nil ->
        Logger.debug("[bridge:repl] Transport not configured, skipping control_request")

      transport ->
        event = Map.put(request, "session_id", s.current_session_id)
        transport[:write].(event)
        Logger.debug("[bridge:repl] Sent control_request request_id=#{request["request_id"]}")
    end

    :ok
  end

  defp handle_send_control_response(state, response) do
    s = Agent.get(state, & &1)

    case s.transport do
      nil ->
        Logger.debug("[bridge:repl] Transport not configured, skipping control_response")

      transport ->
        event = Map.put(response, "session_id", s.current_session_id)
        transport[:write].(event)
        Logger.debug("[bridge:repl] Sent control_response")
    end

    :ok
  end

  defp handle_send_control_cancel_request(state, request_id) do
    s = Agent.get(state, & &1)

    case s.transport do
      nil ->
        Logger.debug("[bridge:repl] Transport not configured, skipping control_cancel_request")

      transport ->
        s2 = Agent.get(state, & &1)
        event = %{
          "type" => "control_cancel_request",
          "request_id" => request_id,
          "session_id" => s2.current_session_id
        }
        transport[:write].(event)
        Logger.debug("[bridge:repl] Sent control_cancel_request request_id=#{request_id}")
    end

    :ok
  end

  defp handle_send_result(state) do
    s = Agent.get(state, & &1)

    case s.transport do
      nil ->
        Logger.debug("[bridge:repl] sendResult: skipping, transport not configured session=#{s.current_session_id}")

      transport ->
        s2 = Agent.get(state, & &1)
        transport[:write].(Messaging.make_result_message(s2.current_session_id))
        Logger.debug("[bridge:repl] Sent result for session=#{s2.current_session_id}")
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private: teardown
  # ---------------------------------------------------------------------------

  defp do_teardown(state, api, dir, archive_session, on_state_change, perpetual, capacity_wake) do
    s = Agent.get(state, & &1)

    if s.teardown_started do
      Logger.debug("[bridge:repl] Teardown already in progress, skipping")
    else
      Agent.update(state, &%{&1 | teardown_started: true})
      teardown_start = System.system_time(:millisecond)

      s2 = Agent.get(state, & &1)
      Logger.debug("[bridge:repl] Teardown starting: env=#{s2.environment_id} session=#{s2.current_session_id}")

      # Abort poll loop via capacity wake
      CapacityWake.wake(capacity_wake)

      # Capture live seq before close
      final_seq =
        if s2.transport,
          do: s2.transport[:get_last_sequence_num].(),
          else: 0

      Agent.update(state, fn st ->
        %{st | last_transport_sequence_num: max(st.last_transport_sequence_num, final_seq)}
      end)

      if perpetual do
        # Perpetual teardown: local only, do not signal server
        Agent.update(state, &%{&1 | transport: nil})

        Agent.update(state, fn st ->
          %{st | flush_gate: FlushGate.drop(st.flush_gate)}
        end)

        Pointer.write_bridge_pointer(dir, %{
          session_id: s2.current_session_id,
          environment_id: s2.environment_id,
          source: "repl"
        })

        Logger.debug("[bridge:repl] Teardown (perpetual): leaving env=#{s2.environment_id} session=#{s2.current_session_id} alive on server, duration=#{System.system_time(:millisecond) - teardown_start}ms")
      else
        # Normal teardown: fire result, stop work, archive, close, deregister
        teardown_transport = s2.transport
        Agent.update(state, fn st ->
          %{st | transport: nil, flush_gate: FlushGate.drop(st.flush_gate)}
        end)

        if teardown_transport do
          teardown_transport[:write].(Messaging.make_result_message(s2.current_session_id))
        end

        # Stop work and archive in parallel
        stop_work_task =
          if s2.current_work_id do
            Task.async(fn ->
              api[:stop_work].(s2.environment_id, s2.current_work_id, true)
              Logger.debug("[bridge:repl] Teardown: stopWork completed")
            end)
          else
            Task.async(fn -> :ok end)
          end

        archive_task =
          Task.async(fn ->
            if archive_session, do: archive_session.(s2.current_session_id)
          end)

        Task.await(stop_work_task, 5_000)
        Task.await(archive_task, 5_000)

        if teardown_transport, do: teardown_transport[:close].()
        Logger.debug("[bridge:repl] Teardown: transport closed")

        api[:deregister_environment].(s2.environment_id)

        # Clear crash-recovery pointer
        Pointer.clear_bridge_pointer(dir)

        Logger.debug("[bridge:repl] Teardown complete: env=#{s2.environment_id} duration=#{System.system_time(:millisecond) - teardown_start}ms")
      end
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private: environment registration
  # ---------------------------------------------------------------------------

  defp register_environment(api, bridge_config, prior, dir) do
    case api[:register_bridge_environment].(bridge_config) do
      {:ok, %{"environment_id" => env_id, "environment_secret" => env_secret}} ->
        {:ok, env_id, env_secret}

      {:error, reason} ->
        # Clear stale pointer if it may be the cause
        if prior, do: Pointer.clear_bridge_pointer(dir)
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: utilities
  # ---------------------------------------------------------------------------

  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4), e::binary-size(12)>> = hex
      "#{a}-#{b}-#{c}-#{d}-#{e}"
    end)
  end
end
