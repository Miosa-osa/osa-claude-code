defmodule ClaudeCode.Bridge.RemoteBridgeCore do
  @moduledoc """
  Env-less Remote Control bridge core.

  Ported from: src/bridge/remoteBridgeCore.ts

  "Env-less" = no Environments API layer. Distinct from "CCR v2" (the
  /worker/* transport protocol) — the env-based path (ReplBridge) can also
  use CCR v2 transport. This module is about removing the poll/dispatch
  layer, not about which transport protocol is underneath.

  Connection flow:
  1. POST /v1/code/sessions              (OAuth, no env_id)  → session.id
  2. POST /v1/code/sessions/{id}/bridge  (OAuth)             → worker_jwt + expires_in + api_base_url + worker_epoch
  3. createV2ReplTransport(worker_jwt, worker_epoch)         → SSE + CCRClient
  4. createTokenRefreshScheduler                             → proactive /bridge re-call
  5. 401 on SSE → rebuild transport with fresh /bridge credentials

  No register/poll/ack/stop/heartbeat/deregister environment lifecycle.

  Gated by `tengu_bridge_repl_v2` GrowthBook flag in `InitReplBridge`.
  REPL-only — daemon/print stay on env-based.
  """

  require Logger

  alias ClaudeCode.Bridge.{
    CodeSessionApi,
    DebugUtils,
    FlushGate,
    Messaging,
    ReplBridgeTransport,
    SessionIdCompat,
    WorkSecret
  }

  alias ClaudeCode.Bridge.JwtUtils

  @anthropic_version "2023-06-01"

  @type params :: %{
          required(:base_url) => String.t(),
          required(:org_uuid) => String.t(),
          required(:title) => String.t(),
          required(:get_access_token) => (() -> String.t() | nil),
          optional(:on_auth_401) => ((String.t()) -> boolean()),
          required(:to_sdk_messages) => (([map()]) -> [map()]),
          required(:initial_history_cap) => non_neg_integer(),
          optional(:initial_messages) => [map()],
          optional(:on_inbound_message) => ((map()) -> any()),
          optional(:on_user_message) => ((String.t(), String.t()) -> boolean()),
          optional(:on_permission_response) => ((map()) -> any()),
          optional(:on_interrupt) => (() -> any()),
          optional(:on_set_model) => ((String.t() | nil) -> any()),
          optional(:on_set_max_thinking_tokens) => ((non_neg_integer() | nil) -> any()),
          optional(:on_set_permission_mode) =>
            ((atom()) -> {:ok, true} | {:error, String.t()}),
          optional(:on_state_change) => ((atom(), String.t() | nil) -> any()),
          optional(:outbound_only) => boolean(),
          optional(:tags) => [String.t()]
        }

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
          teardown: (() -> :ok)
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Create a session, fetch a worker JWT, connect the v2 transport.

  Returns `{:ok, handle}` on success, `{:ok, nil}` on any pre-flight failure
  (session create failed, /bridge failed, transport setup failed).
  """
  @spec init_env_less_bridge_core(params()) :: {:ok, handle() | nil} | {:error, term()}
  def init_env_less_bridge_core(params) do
    %{
      base_url: base_url,
      org_uuid: org_uuid,
      title: title,
      get_access_token: get_access_token,
      to_sdk_messages: to_sdk_messages,
      initial_history_cap: initial_history_cap
    } = params

    on_auth_401 = Map.get(params, :on_auth_401)
    initial_messages = Map.get(params, :initial_messages, [])
    on_inbound_message = Map.get(params, :on_inbound_message)
    on_user_message = Map.get(params, :on_user_message)
    on_permission_response = Map.get(params, :on_permission_response)
    on_interrupt = Map.get(params, :on_interrupt)
    on_set_model = Map.get(params, :on_set_model)
    on_set_max_thinking_tokens = Map.get(params, :on_set_max_thinking_tokens)
    on_set_permission_mode = Map.get(params, :on_set_permission_mode)
    on_state_change = Map.get(params, :on_state_change)
    outbound_only = Map.get(params, :outbound_only, false)
    tags = Map.get(params, :tags, [])

    cfg = ClaudeCode.Bridge.EnvLessBridgeConfig.get()

    # ── 1. Create session (POST /v1/code/sessions) ──────────────────────────
    access_token = get_access_token.()

    if is_nil(access_token) do
      Logger.debug("[remote-bridge] No OAuth token")
      {:ok, nil}
    else
      with {:ok, session_id} <-
             with_retry(
               fn -> CodeSessionApi.create_code_session(base_url, access_token, title, cfg.http_timeout_ms, tags) end,
               "createCodeSession",
               cfg
             ),
           _ = Logger.debug("[remote-bridge] Created session #{session_id}"),
           # ── 2. Fetch bridge credentials ──────────────────────────────────
           {:ok, credentials} <-
             with_retry(
               fn ->
                 fetch_remote_credentials(session_id, base_url, access_token, cfg.http_timeout_ms)
               end,
               "fetchRemoteCredentials",
               cfg
             ),
           _ =
             Logger.debug(
               "[remote-bridge] Fetched bridge credentials (expires_in=#{credentials.expires_in}s)"
             ),
           # ── 3. Build v2 transport ────────────────────────────────────────
           session_url = WorkSecret.build_ccr_v2_sdk_url(credentials.api_base_url, session_id),
           _ = Logger.debug("[remote-bridge] v2 session URL: #{session_url}"),
           {:ok, transport} <-
             build_transport(credentials, session_url, session_id, cfg, outbound_only) do
        Logger.debug(
          "[remote-bridge] v2 transport created (epoch=#{credentials.worker_epoch})"
        )

        if on_state_change, do: on_state_change.(:ready, nil)

        # ── 4. State (Agent-backed mutable bridge state) ─────────────────────
        {:ok, state} =
          Agent.start_link(fn ->
            # Seed initial message UUIDs for echo dedup
            initial_uuids =
              Enum.reduce(initial_messages, MapSet.new(), fn msg, acc ->
                MapSet.put(acc, msg["uuid"])
              end)

            %{
              transport: transport,
              recent_posted_uuids: Messaging.new_bounded_uuid_set(cfg.uuid_dedup_buffer_size),
              initial_message_uuids: initial_uuids,
              recent_inbound_uuids: Messaging.new_bounded_uuid_set(cfg.uuid_dedup_buffer_size),
              flush_gate: FlushGate.new(),
              initial_flush_done: false,
              torn_down: false,
              auth_recovery_in_flight: false,
              user_message_callback_done: is_nil(on_user_message),
              connect_cause: :initial,
              connect_deadline: nil,
              refresh: nil
            }
          end)

        # Also seed recent_posted_uuids with initial message UUIDs
        Enum.each(initial_messages, fn msg ->
          Agent.update(state, fn s ->
            %{s | recent_posted_uuids: Messaging.bounded_uuid_set_add(s.recent_posted_uuids, msg["uuid"])}
          end)
        end)

        # ── 5. JWT refresh scheduler ──────────────────────────────────────────
        refresh =
          JwtUtils.create_token_refresh_scheduler(
            get_access_token: fn ->
              # Unconditionally refresh OAuth before calling /bridge
              stale = get_access_token.()
              if on_auth_401, do: on_auth_401.(stale || "")
              get_access_token.() || stale
            end,
            on_refresh: fn sid, oauth_token ->
              spawn(fn ->
                s = Agent.get(state, & &1)

                if s.auth_recovery_in_flight or s.torn_down do
                  Logger.debug(
                    "[remote-bridge] Recovery already in flight, skipping proactive refresh"
                  )
                else
                  Agent.update(state, &%{&1 | auth_recovery_in_flight: true})

                  try do
                    case with_retry(
                           fn ->
                             fetch_remote_credentials(
                               sid,
                               base_url,
                               oauth_token,
                               cfg.http_timeout_ms
                             )
                           end,
                           "fetchRemoteCredentials (proactive)",
                           cfg
                         ) do
                      {:ok, fresh} ->
                        s2 = Agent.get(state, & &1)

                        unless s2.torn_down do
                          rebuild_transport(state, fresh, :proactive_refresh, session_id, cfg, outbound_only, on_state_change, on_inbound_message, on_permission_response, on_interrupt, on_set_model, on_set_max_thinking_tokens, on_set_permission_mode, base_url, org_uuid, get_access_token, on_auth_401, to_sdk_messages, initial_history_cap, initial_messages, on_user_message, s2.refresh)
                          Logger.debug("[remote-bridge] Transport rebuilt (proactive refresh)")
                        end

                      {:error, _} ->
                        Logger.error("[remote-bridge] Proactive refresh failed (no credentials)")
                        s2 = Agent.get(state, & &1)

                        unless s2.torn_down do
                          if on_state_change, do: on_state_change.(:failed, "Refresh failed")
                        end
                    end
                  after
                    Agent.update(state, &%{&1 | auth_recovery_in_flight: false})
                  end
                end
              end)
            end,
            label: "remote",
            refresh_buffer_ms: cfg.token_refresh_buffer_ms
          )

        # Store refresh handle in state so the on_refresh callback can access it
        Agent.update(state, &%{&1 | refresh: refresh})

        refresh[:schedule_from_expires_in].(session_id, credentials.expires_in)

        # ── 6. Wire transport callbacks ───────────────────────────────────────
        wire_transport_callbacks(
          state,
          session_id,
          cfg,
          to_sdk_messages,
          initial_messages,
          initial_history_cap,
          on_inbound_message,
          on_permission_response,
          on_interrupt,
          on_set_model,
          on_set_max_thinking_tokens,
          on_set_permission_mode,
          on_state_change,
          outbound_only,
          base_url,
          org_uuid,
          get_access_token,
          on_auth_401,
          on_user_message,
          refresh
        )

        # Start flush gate before connect if we have initial messages
        if initial_messages != [] do
          Agent.update(state, fn s ->
            %{s | flush_gate: FlushGate.start(s.flush_gate)}
          end)
        end

        s = Agent.get(state, & &1)
        s.transport[:connect].()

        # Register cleanup
        cleanup_ref = ClaudeCode.CleanupRegistry.register_cleanup(fn ->
          do_teardown(state, session_id, base_url, org_uuid, get_access_token, on_auth_401, cfg, outbound_only, refresh)
        end)

        # ── 10. Return handle ─────────────────────────────────────────────────
        {:ok, build_handle(state, session_id, credentials, session_id, to_sdk_messages, on_user_message, outbound_only, cleanup_ref, base_url, org_uuid, get_access_token, on_auth_401, cfg, refresh)}
      else
        {:error, :session_create_failed} ->
          if on_state_change, do: on_state_change.(:failed, "Session creation failed — see debug log")
          DebugUtils.log_bridge_skip("v2_session_create_failed", nil, true)
          {:ok, nil}

        {:error, :credentials_failed} ->
          if on_state_change, do: on_state_change.(:failed, "Remote credentials fetch failed — see debug log")
          DebugUtils.log_bridge_skip("v2_remote_creds_failed", nil, true)
          {:ok, nil}

        {:error, reason} ->
          Logger.error("[remote-bridge] Init failed: #{inspect(reason)}")
          {:ok, nil}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: build handle
  # ---------------------------------------------------------------------------

  defp build_handle(state, session_id, credentials, _bridge_session_id, to_sdk_messages, on_user_message, outbound_only, _cleanup_ref, base_url, org_uuid, get_access_token, on_auth_401, cfg, refresh) do
    %{
      bridge_session_id: session_id,
      environment_id: "",
      session_ingress_url: credentials.api_base_url,
      write_messages: fn messages ->
        handle_write_messages(state, messages, session_id, to_sdk_messages, on_user_message)
      end,
      write_sdk_messages: fn messages ->
        handle_write_sdk_messages(state, messages, session_id)
      end,
      send_control_request: fn request ->
        handle_send_control_request(state, request, session_id)
      end,
      send_control_response: fn response ->
        handle_send_control_response(state, response, session_id)
      end,
      send_control_cancel_request: fn request_id ->
        handle_send_control_cancel_request(state, request_id, session_id)
      end,
      send_result: fn ->
        handle_send_result(state, session_id)
      end,
      teardown: fn ->
        do_teardown(state, session_id, base_url, org_uuid, get_access_token, on_auth_401, cfg, outbound_only, refresh)
      end
    }
  end

  # ---------------------------------------------------------------------------
  # Private: transport callbacks
  # ---------------------------------------------------------------------------

  defp wire_transport_callbacks(
         state,
         session_id,
         cfg,
         to_sdk_messages,
         initial_messages,
         initial_history_cap,
         on_inbound_message,
         on_permission_response,
         on_interrupt,
         on_set_model,
         on_set_max_thinking_tokens,
         on_set_permission_mode,
         on_state_change,
         outbound_only,
         base_url,
         org_uuid,
         get_access_token,
         on_auth_401,
         on_user_message,
         refresh
       ) do
    s = Agent.get(state, & &1)
    transport = s.transport

    transport[:set_on_connect].(fn ->
      Logger.debug("[remote-bridge] v2 transport connected")
      Agent.update(state, fn st -> %{st | connect_cause: :initial} end)

      s2 = Agent.get(state, & &1)

      if not s2.initial_flush_done and initial_messages != [] do
        Agent.update(state, &%{&1 | initial_flush_done: true})
        flush_transport = Agent.get(state, & &1.transport)

        Task.start(fn ->
          flush_history(state, initial_messages, to_sdk_messages, session_id, initial_history_cap)
        end)

        # After flush, drain the gate and signal connected
        Task.start(fn ->
          Process.sleep(100)
          s3 = Agent.get(state, & &1)

          unless s3.transport != flush_transport or s3.torn_down or s3.auth_recovery_in_flight do
            drain_flush_gate(state, to_sdk_messages, session_id)
            if on_state_change, do: on_state_change.(:connected, nil)
          end
        end)
      else
        s3 = Agent.get(state, & &1)

        unless s3.flush_gate.active do
          if on_state_change, do: on_state_change.(:connected, nil)
        end
      end
    end)

    transport[:set_on_data].(fn data ->
      s2 = Agent.get(state, & &1)

      Messaging.handle_ingress_message(
        data,
        s2.recent_posted_uuids,
        s2.recent_inbound_uuids,
        on_inbound_message,
        if(on_permission_response,
          do: fn res ->
            s2.transport[:report_state].("running")
            on_permission_response.(res)
          end
        ),
        fn req ->
          Messaging.handle_server_control_request(req, %{
            transport: s2.transport,
            session_id: session_id,
            on_interrupt: on_interrupt,
            on_set_model: on_set_model,
            on_set_max_thinking_tokens: on_set_max_thinking_tokens,
            on_set_permission_mode: on_set_permission_mode,
            outbound_only: outbound_only
          })
        end
      )
    end)

    transport[:set_on_close].(fn code ->
      s2 = Agent.get(state, & &1)
      if not s2.torn_down do
        Logger.debug("[remote-bridge] v2 transport closed (code=#{code})")

        if code == 401 and not s2.auth_recovery_in_flight do
          spawn(fn ->
            recover_from_auth_failure(
              state,
              session_id,
              base_url,
              org_uuid,
              get_access_token,
              on_auth_401,
              cfg,
              outbound_only,
              on_state_change,
              on_inbound_message,
              on_permission_response,
              on_interrupt,
              on_set_model,
              on_set_max_thinking_tokens,
              on_set_permission_mode,
              to_sdk_messages,
              initial_messages,
              initial_history_cap,
              on_user_message,
              refresh
            )
          end)
        else
          if on_state_change, do: on_state_change.(:failed, "Transport closed (code #{code})")
        end
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Private: transport rebuild
  # ---------------------------------------------------------------------------

  defp rebuild_transport(state, fresh, cause, session_id, cfg, outbound_only, on_state_change, on_inbound_message, on_permission_response, on_interrupt, on_set_model, on_set_max_thinking_tokens, on_set_permission_mode, base_url, org_uuid, get_access_token, on_auth_401, to_sdk_messages, initial_history_cap, initial_messages, on_user_message, fresh) do
    Agent.update(state, &%{&1 | connect_cause: cause})

    # Gate writes during rebuild
    Agent.update(state, fn s ->
      %{s | flush_gate: FlushGate.start(s.flush_gate)}
    end)

    try do
      s = Agent.get(state, & &1)
      seq = s.transport[:get_last_sequence_num].()
      s.transport[:close].()

      session_url = WorkSecret.build_ccr_v2_sdk_url(fresh.api_base_url, session_id)

      case build_transport(fresh, session_url, session_id, cfg, outbound_only, seq) do
        {:ok, new_transport} ->
          s2 = Agent.get(state, & &1)

          if s2.torn_down do
            # Teardown fired during async window — don't wire/connect/schedule
            new_transport[:close].()
          else
            Agent.update(state, &%{&1 | transport: new_transport})

            wire_transport_callbacks(
              state,
              session_id,
              cfg,
              to_sdk_messages,
              initial_messages,
              initial_history_cap,
              on_inbound_message,
              on_permission_response,
              on_interrupt,
              on_set_model,
              on_set_max_thinking_tokens,
              on_set_permission_mode,
              on_state_change,
              outbound_only,
              base_url,
              org_uuid,
              get_access_token,
              on_auth_401,
              on_user_message,
              fresh
            )

            new_transport[:connect].()
            fresh[:schedule_from_expires_in].(session_id, fresh.expires_in)
            drain_flush_gate(state, to_sdk_messages, session_id)
          end

        {:error, reason} ->
          Logger.error("[remote-bridge] Transport rebuild failed: #{inspect(reason)}")
          if on_state_change, do: on_state_change.(:failed, "Transport rebuild failed")
      end
    after
      # Drop flush gate on failure paths too
      Agent.update(state, fn s ->
        %{s | flush_gate: FlushGate.drop(s.flush_gate)}
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: 401 recovery
  # ---------------------------------------------------------------------------

  defp recover_from_auth_failure(state, session_id, base_url, org_uuid, get_access_token, on_auth_401, cfg, outbound_only, on_state_change, on_inbound_message, on_permission_response, on_interrupt, on_set_model, on_set_max_thinking_tokens, on_set_permission_mode, to_sdk_messages, initial_messages, initial_history_cap, on_user_message, fresh) do
    s = Agent.get(state, & &1)
    if not s.auth_recovery_in_flight do
      Agent.update(state, &%{&1 | auth_recovery_in_flight: true})

      if on_state_change, do: on_state_change.(:reconnecting, "JWT expired — refreshing")
      Logger.debug("[remote-bridge] 401 on SSE — attempting JWT refresh")

      try do
        stale = get_access_token.()
        if on_auth_401, do: on_auth_401.(stale || "")
        oauth_token = get_access_token.() || stale

        s2 = Agent.get(state, & &1)

        if is_nil(oauth_token) or s2.torn_down do
          unless s2.torn_down do
            if on_state_change, do: on_state_change.(:failed, "JWT refresh failed: no OAuth token")
          end
        else
          case with_retry(
                 fn -> fetch_remote_credentials(session_id, base_url, oauth_token, cfg.http_timeout_ms) end,
                 "fetchRemoteCredentials (recovery)",
                 cfg
               ) do
            {:ok, fresh} ->
              s3 = Agent.get(state, & &1)

              unless s3.torn_down do
                Agent.update(state, &%{&1 | initial_flush_done: false})

                rebuild_transport(state, fresh, :auth_401_recovery, session_id, cfg, outbound_only, on_state_change, on_inbound_message, on_permission_response, on_interrupt, on_set_model, on_set_max_thinking_tokens, on_set_permission_mode, base_url, org_uuid, get_access_token, on_auth_401, to_sdk_messages, initial_history_cap, initial_messages, on_user_message, fresh)
                Logger.debug("[remote-bridge] Transport rebuilt after 401")
              end

            {:error, _} ->
              s3 = Agent.get(state, & &1)

              unless s3.torn_down do
                if on_state_change, do: on_state_change.(:failed, "JWT refresh failed after 401")
              end
          end
        end
      after
        Agent.update(state, &%{&1 | auth_recovery_in_flight: false})
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: flush + drain
  # ---------------------------------------------------------------------------

  defp drain_flush_gate(state, to_sdk_messages, session_id) do
    s = Agent.get(state, & &1)
    {msgs, new_gate} = FlushGate.end_flush(s.flush_gate)

    Agent.update(state, &%{&1 | flush_gate: new_gate})

    if msgs != [] do
      new_recent = Enum.reduce(msgs, s.recent_posted_uuids, fn msg, acc ->
        Messaging.bounded_uuid_set_add(acc, msg["uuid"])
      end)

      Agent.update(state, &%{&1 | recent_posted_uuids: new_recent})

      events = to_sdk_messages.(msgs) |> Enum.map(&Map.put(&1, "session_id", session_id))

      if Enum.any?(msgs, &(&1["type"] == "user")) do
        s2 = Agent.get(state, & &1)
        s2.transport[:report_state].("running")
      end

      Logger.debug("[remote-bridge] Drained #{length(msgs)} queued message(s) after flush")
      s2 = Agent.get(state, & &1)
      s2.transport[:write_batch].(events)
    end
  end

  defp flush_history(state, msgs, to_sdk_messages, session_id, initial_history_cap) do
    eligible = Enum.filter(msgs, &Messaging.eligible_bridge_message?/1)

    capped =
      if initial_history_cap > 0 and length(eligible) > initial_history_cap do
        Enum.take(eligible, -initial_history_cap)
      else
        eligible
      end

    if length(capped) < length(eligible) do
      Logger.debug(
        "[remote-bridge] Capped initial flush: #{length(eligible)} -> #{length(capped)} (cap=#{initial_history_cap})"
      )
    end

    events = to_sdk_messages.(capped) |> Enum.map(&Map.put(&1, "session_id", session_id))

    if events != [] do
      last_eligible = List.last(eligible)

      if last_eligible && last_eligible["type"] == "user" do
        s = Agent.get(state, & &1)
        s.transport[:report_state].("running")
      end

      Logger.debug("[remote-bridge] Flushing #{length(events)} history events")
      s = Agent.get(state, & &1)
      s.transport[:write_batch].(events)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: handle operations
  # ---------------------------------------------------------------------------

  defp handle_write_messages(state, messages, session_id, to_sdk_messages, on_user_message) do
    s = Agent.get(state, & &1)

    filtered =
      Enum.filter(messages, fn m ->
        Messaging.eligible_bridge_message?(m) and
          not MapSet.member?(s.initial_message_uuids, m["uuid"]) and
          not Messaging.bounded_uuid_set_member?(s.recent_posted_uuids, m["uuid"])
      end)

    if filtered != [] do
      # Fire onUserMessage for title derivation
      unless s.user_message_callback_done do
        done =
          Enum.reduce_while(filtered, false, fn m, _acc ->
            case Messaging.extract_title_text(m) do
              nil -> {:cont, false}
              text ->
                if on_user_message && on_user_message.(text, session_id) do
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

      if FlushGate.enqueue?(s2.flush_gate, filtered) do
        Logger.debug("[remote-bridge] Queued #{length(filtered)} message(s) during flush")
        Agent.update(state, fn st ->
          %{st | flush_gate: FlushGate.enqueue(st.flush_gate, filtered)}
        end)
      else
        new_recent = Enum.reduce(filtered, s2.recent_posted_uuids, fn msg, acc ->
          Messaging.bounded_uuid_set_add(acc, msg["uuid"])
        end)

        Agent.update(state, &%{&1 | recent_posted_uuids: new_recent})

        events = to_sdk_messages.(filtered) |> Enum.map(&Map.put(&1, "session_id", session_id))

        if Enum.any?(filtered, &(&1["type"] == "user")) do
          s3 = Agent.get(state, & &1)
          s3.transport[:report_state].("running")
        end

        Logger.debug("[remote-bridge] Sending #{length(filtered)} message(s)")
        s3 = Agent.get(state, & &1)
        s3.transport[:write_batch].(events)
      end
    end

    :ok
  end

  defp handle_write_sdk_messages(state, messages, session_id) do
    s = Agent.get(state, & &1)

    filtered = Enum.filter(messages, fn m ->
      is_nil(m["uuid"]) or not Messaging.bounded_uuid_set_member?(s.recent_posted_uuids, m["uuid"])
    end)

    if filtered != [] do
      new_recent = Enum.reduce(filtered, s.recent_posted_uuids, fn msg, acc ->
        if msg["uuid"], do: Messaging.bounded_uuid_set_add(acc, msg["uuid"]), else: acc
      end)

      Agent.update(state, &%{&1 | recent_posted_uuids: new_recent})

      events = Enum.map(filtered, &Map.put(&1, "session_id", session_id))
      s2 = Agent.get(state, & &1)
      s2.transport[:write_batch].(events)
    end

    :ok
  end

  defp handle_send_control_request(state, request, session_id) do
    s = Agent.get(state, & &1)

    if s.auth_recovery_in_flight do
      Logger.debug(
        "[remote-bridge] Dropping control_request during 401 recovery: #{request["request_id"]}"
      )
    else
      event = Map.put(request, "session_id", session_id)

      if get_in(request, ["request", "subtype"]) == "can_use_tool" do
        s.transport[:report_state].("requires_action")
      end

      s.transport[:write].(event)
      Logger.debug("[remote-bridge] Sent control_request request_id=#{request["request_id"]}")
    end

    :ok
  end

  defp handle_send_control_response(state, response, session_id) do
    s = Agent.get(state, & &1)

    if s.auth_recovery_in_flight do
      Logger.debug("[remote-bridge] Dropping control_response during 401 recovery")
    else
      event = Map.put(response, "session_id", session_id)
      s.transport[:report_state].("running")
      s.transport[:write].(event)
      Logger.debug("[remote-bridge] Sent control_response")
    end

    :ok
  end

  defp handle_send_control_cancel_request(state, request_id, session_id) do
    s = Agent.get(state, & &1)

    if s.auth_recovery_in_flight do
      Logger.debug(
        "[remote-bridge] Dropping control_cancel_request during 401 recovery: #{request_id}"
      )
    else
      event = %{
        "type" => "control_cancel_request",
        "request_id" => request_id,
        "session_id" => session_id
      }

      s.transport[:report_state].("running")
      s.transport[:write].(event)
      Logger.debug("[remote-bridge] Sent control_cancel_request request_id=#{request_id}")
    end

    :ok
  end

  defp handle_send_result(state, session_id) do
    s = Agent.get(state, & &1)

    if s.auth_recovery_in_flight do
      Logger.debug("[remote-bridge] Dropping result during 401 recovery")
    else
      s.transport[:report_state].("idle")
      s.transport[:write].(Messaging.make_result_message(session_id))
      Logger.debug("[remote-bridge] Sent result")
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private: teardown
  # ---------------------------------------------------------------------------

  defp do_teardown(state, session_id, base_url, org_uuid, get_access_token, on_auth_401, cfg, outbound_only, refresh) do
    s = Agent.get(state, & &1)

    unless s.torn_down do
      Agent.update(state, &%{&1 | torn_down: true})
      refresh[:cancel_all].()

      Agent.update(state, fn st ->
        %{st | flush_gate: FlushGate.drop(st.flush_gate)}
      end)

      s2 = Agent.get(state, & &1)

      # Fire result before archive
      s2.transport[:report_state].("idle")
      s2.transport[:write].(Messaging.make_result_message(session_id))

      token = get_access_token.()

      status = archive_session(session_id, base_url, token, org_uuid, cfg.teardown_archive_timeout_ms)

      # Retry on 401
      final_status =
        if status == 401 and on_auth_401 do
          try do
            on_auth_401.(token || "")
            new_token = get_access_token.()
            archive_session(session_id, base_url, new_token, org_uuid, cfg.teardown_archive_timeout_ms)
          rescue
            e ->
              Logger.error("[remote-bridge] Teardown 401 retry threw: #{Exception.message(e)}")
              status
          end
        else
          status
        end

      s3 = Agent.get(state, & &1)
      s3.transport[:close].()

      Logger.debug("[remote-bridge] Torn down (archive=#{inspect(final_status)})")
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private: HTTP helpers
  # ---------------------------------------------------------------------------

  defp build_transport(credentials, session_url, session_id, cfg, outbound_only, initial_seq \\ 0) do
    ReplBridgeTransport.create_v2_repl_transport(
      session_url: session_url,
      ingress_token: credentials.worker_jwt,
      session_id: session_id,
      initial_sequence_num: initial_seq,
      epoch: credentials.worker_epoch,
      heartbeat_interval_ms: cfg.heartbeat_interval_ms,
      heartbeat_jitter_fraction: cfg.heartbeat_jitter_fraction,
      get_auth_token: fn -> credentials.worker_jwt end,
      outbound_only: outbound_only
    )
  end

  @doc """
  Fetch remote credentials (worker JWT, epoch, api_base_url) from
  `POST /v1/code/sessions/{id}/bridge`.

  This CLI-side wrapper applies the CLAUDE_BRIDGE_BASE_URL dev override and
  injects the trusted-device token.
  """
  @spec fetch_remote_credentials(String.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, CodeSessionApi.remote_credentials()} | {:error, :fetch_failed}
  def fetch_remote_credentials(session_id, base_url, access_token, timeout_ms) do
    trusted_token = ClaudeCode.Bridge.Trust.get_trusted_device_token()

    case CodeSessionApi.fetch_remote_credentials(
           session_id,
           base_url,
           access_token,
           timeout_ms,
           trusted_token
         ) do
      {:ok, creds} ->
        # Apply dev override if set
        final_creds =
          case ClaudeCode.Bridge.Config.get_bridge_base_url_override() do
            nil -> creds
            _override -> %{creds | api_base_url: base_url}
          end

        {:ok, final_creds}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp archive_session(session_id, base_url, access_token, org_uuid, timeout_ms)
       when is_nil(access_token) do
    Logger.debug("[remote-bridge] Archive skipped (no token)")
    :no_token
  end

  defp archive_session(session_id, base_url, access_token, org_uuid, timeout_ms) do
    # Archive lives at the compat layer (/v1/sessions/*, not /v1/code/sessions)
    compat_id = SessionIdCompat.to_compat_session_id(session_id)
    url = "#{base_url}/v1/sessions/#{compat_id}/archive"

    headers = [
      {"authorization", "Bearer #{access_token}"},
      {"content-type", "application/json"},
      {"anthropic-version", @anthropic_version},
      {"anthropic-beta", "ccr-byoc-2025-07-29"},
      {"x-organization-uuid", org_uuid}
    ]

    case :httpc.request(
           :post,
           {String.to_charlist(url), Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end), ~c"application/json", ~c"{}"},
           [{:timeout, timeout_ms}],
           []
         ) do
      {:ok, {{_, status, _}, _headers, _body}} ->
        Logger.debug("[remote-bridge] Archive #{compat_id} status=#{status}")
        status

      {:error, {:timeout, _}} ->
        Logger.debug("[remote-bridge] Archive timed out")
        :timeout

      {:error, reason} ->
        Logger.debug("[remote-bridge] Archive failed: #{inspect(reason)}")
        :error
    end
  end

  @doc false
  # Retry an async init call with exponential backoff + jitter.
  defp with_retry(fun, label, cfg) do
    max = cfg.init_retry_max_attempts

    Enum.reduce_while(1..max, {:error, :all_attempts_failed}, fn attempt, _acc ->
      case fun.() do
        {:ok, value} ->
          {:halt, {:ok, value}}

        {:error, _} = err ->
          if attempt < max do
            base = cfg.init_retry_base_delay_ms * round(:math.pow(2, attempt - 1))
            jitter = trunc(base * cfg.init_retry_jitter_fraction * (2 * :rand.uniform() - 1))
            delay = min(base + jitter, cfg.init_retry_max_delay_ms)

            Logger.debug(
              "[remote-bridge] #{label} failed (attempt #{attempt}/#{max}), retrying in #{round(delay)}ms"
            )

            Process.sleep(round(delay))
            {:cont, err}
          else
            {:halt, err}
          end

        nil ->
          if attempt < max do
            base = cfg.init_retry_base_delay_ms * round(:math.pow(2, attempt - 1))
            jitter = trunc(base * cfg.init_retry_jitter_fraction * (2 * :rand.uniform() - 1))
            delay = min(base + jitter, cfg.init_retry_max_delay_ms)

            Logger.debug(
              "[remote-bridge] #{label} failed (attempt #{attempt}/#{max}), retrying in #{round(delay)}ms"
            )

            Process.sleep(round(delay))
            {:cont, {:error, :nil_result}}
          else
            {:halt, {:error, :nil_result}}
          end
      end
    end)
  end
end
