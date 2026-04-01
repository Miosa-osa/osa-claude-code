defmodule ClaudeCode.Bridge.InitReplBridge do
  # Macro must be defined before any function that uses it
  defmacrop return(val) do
    quote do
      throw({:early_return, unquote(val)})
    end
  end

  @moduledoc """
  REPL-specific wrapper around the bridge core initialization.

  Ported from: src/bridge/initReplBridge.ts

  Owns the bootstrap-state reads — gates, cwd, session ID, git context,
  OAuth tokens, title derivation — then delegates to either:
  - `RemoteBridgeCore.init_env_less_bridge_core/1` (v2 env-less path, when
    `tengu_bridge_repl_v2` GrowthBook flag is enabled)
  - `ReplBridge.init_bridge_core/1` (v1 env-based path, register/poll/ack)

  Split from `ReplBridge` because `getCurrentSessionTitle` transitively
  pulls in the entire slash command tree (~1300 modules in the TS codebase).
  Keeping bridge core in a file that doesn't touch session storage lets
  daemon/SDK import the core without bloating the bundle.

  Called from `useReplBridge` (auto-start) and the `-p` mode SDK path.
  """

  require Logger

  alias ClaudeCode.Bridge.{
    Config,
    CreateSession,
    DebugUtils,
    Enabled,
    EnvLessBridgeConfig,
    RemoteBridgeCore,
    PollConfig,
    ReplBridge,
    SessionIdCompat
  }

  @title_max_len 50
  @initial_history_cap_feature "tengu_bridge_initial_history_cap"
  @initial_history_cap_default 200
  @initial_history_cap_refresh_ms 5 * 60 * 1_000

  @type init_bridge_options :: %{
          optional(:on_inbound_message) => (map() -> any()),
          optional(:on_permission_response) => (map() -> any()),
          optional(:on_interrupt) => (() -> any()),
          optional(:on_set_model) => ((String.t() | nil) -> any()),
          optional(:on_set_max_thinking_tokens) => ((non_neg_integer() | nil) -> any()),
          optional(:on_set_permission_mode) =>
            ((atom() | String.t()) -> {:ok, true} | {:error, String.t()}),
          optional(:on_state_change) => ((atom(), String.t() | nil) -> any()),
          optional(:initial_messages) => [map()],
          optional(:get_messages) => (() -> [map()]),
          optional(:previously_flushed_uuids) => MapSet.t(),
          optional(:initial_name) => String.t(),
          optional(:perpetual) => boolean(),
          optional(:outbound_only) => boolean(),
          optional(:tags) => [String.t()]
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Initialize the REPL bridge.

  Returns `{:ok, handle}` on success, or `{:ok, nil}` when initialization
  is skipped (bridge not enabled, no OAuth, policy denied, version too old).
  Returns `{:error, reason}` on unexpected failures.
  """
  @spec init_repl_bridge(init_bridge_options()) :: {:ok, map() | nil} | {:error, term()}
  def init_repl_bridge(options \\ %{}) do
    on_state_change = Map.get(options, :on_state_change)

    # Wire the cse_ shim kill switch so to_compat_session_id respects the
    # GrowthBook gate. Daemon/SDK paths skip this — shim defaults to active.
    SessionIdCompat.set_shim_gate(&Enabled.cse_shim_enabled?/0)

    # 1. Runtime gate
    unless Enabled.bridge_enabled_blocking?() do
      DebugUtils.log_bridge_skip("not_enabled", "[bridge:repl] Skipping: bridge not enabled")
      return({:ok, nil})
    end

    # 2. Check OAuth — must be signed in with claude.ai
    unless Config.get_bridge_access_token() do
      DebugUtils.log_bridge_skip("no_oauth", "[bridge:repl] Skipping: no OAuth tokens")
      if on_state_change, do: on_state_change.(:failed, "/login")
      return({:ok, nil})
    end

    # 3. Check organization policy — remote control may be disabled
    ClaudeCode.PolicyLimits.wait_for_policy_limits_to_load()

    unless ClaudeCode.PolicyLimits.policy_allowed?("allow_remote_control") do
      DebugUtils.log_bridge_skip(
        "policy_denied",
        "[bridge:repl] Skipping: allow_remote_control policy not allowed"
      )

      if on_state_change, do: on_state_change.(:failed, "disabled by your organization's policy")
      return({:ok, nil})
    end

    # Cross-process OAuth backoff and refresh checks (unless token override set)
    unless Config.get_bridge_token_override() do
      case check_oauth_backoff_and_refresh(on_state_change) do
        :skip -> return({:ok, nil})
        :continue -> :ok
      end
    end

    # 4. Compute baseUrl
    base_url = Config.get_bridge_base_url()

    # 5. Derive session title
    {title, has_title, has_explicit_title} = derive_initial_title(options)

    # Build the onUserMessage callback for title derivation
    user_message_state =
      {:ok, um_agent} =
        Agent.start_link(fn ->
          %{
            count: 0,
            has_title: has_title,
            has_explicit_title: has_explicit_title,
            title: title,
            last_bridge_session_id: nil,
            gen_seq: 0
          }
        end)

    user_message_state = elem({:ok, um_agent}, 1)

    on_user_message = fn text, bridge_session_id ->
      handle_user_message(text, bridge_session_id, user_message_state, options, base_url)
    end

    initial_history_cap =
      ClaudeCode.GrowthBook.get_feature_value_with_refresh(
        @initial_history_cap_feature,
        @initial_history_cap_default,
        @initial_history_cap_refresh_ms
      )

    # Fetch orgUUID before the v1/v2 branch — both paths need it
    case ClaudeCode.Auth.get_organization_uuid() do
      nil ->
        DebugUtils.log_bridge_skip("no_org_uuid", "[bridge:repl] Skipping: no org UUID")
        if on_state_change, do: on_state_change.(:failed, "/login")
        {:ok, nil}

      org_uuid ->
        init_with_org(options, base_url, org_uuid, title, on_user_message, initial_history_cap, on_state_change)
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Returns {:ok, handle | nil} after deciding v2 vs v1 path
  defp init_with_org(options, base_url, org_uuid, title, on_user_message, initial_history_cap, on_state_change) do
    perpetual = Map.get(options, :perpetual, false)

    # GrowthBook gate: env-less bridge (v2, no Environments API poll layer)
    # perpetual (KAIROS assistant-mode session continuity) is env-coupled —
    # fall back to env-based when set.
    if Enabled.env_less_bridge_enabled?() and not perpetual do
      case EnvLessBridgeConfig.check_min_version(current_version()) do
        nil ->
          Logger.debug("[bridge:repl] Using env-less bridge path (tengu_bridge_repl_v2)")

          RemoteBridgeCore.init_env_less_bridge_core(%{
            base_url: base_url,
            org_uuid: org_uuid,
            title: title,
            get_access_token: &Config.get_bridge_access_token/0,
            on_auth_401: &ClaudeCode.Auth.handle_oauth_401_error/1,
            to_sdk_messages: &ClaudeCode.Messages.to_sdk_messages/1,
            initial_history_cap: initial_history_cap,
            initial_messages: Map.get(options, :initial_messages),
            on_inbound_message: Map.get(options, :on_inbound_message),
            on_user_message: on_user_message,
            on_permission_response: Map.get(options, :on_permission_response),
            on_interrupt: Map.get(options, :on_interrupt),
            on_set_model: Map.get(options, :on_set_model),
            on_set_max_thinking_tokens: Map.get(options, :on_set_max_thinking_tokens),
            on_set_permission_mode: Map.get(options, :on_set_permission_mode),
            on_state_change: Map.get(options, :on_state_change),
            outbound_only: Map.get(options, :outbound_only, false),
            tags: Map.get(options, :tags, [])
          })

        version_error ->
          DebugUtils.log_bridge_skip(
            "version_too_old",
            "[bridge:repl] Skipping: #{version_error}",
            true
          )

          if on_state_change, do: on_state_change.(:failed, "run `claude update` to upgrade")
          {:ok, nil}
      end
    else
      init_v1_path(options, base_url, org_uuid, title, on_user_message, initial_history_cap, on_state_change)
    end
  end

  # v1 path: env-based (register/poll/ack/heartbeat)
  defp init_v1_path(options, base_url, _org_uuid, title, on_user_message, initial_history_cap, on_state_change) do
    case Enabled.check_bridge_min_version() do
      {:error, version_error} ->
        DebugUtils.log_bridge_skip(
          "version_too_old",
          "[bridge:repl] Skipping: #{version_error}"
        )

        if on_state_change, do: on_state_change.(:failed, "run `claude update` to upgrade")
        {:ok, nil}

      :ok ->
        branch = ClaudeCode.Git.get_branch()
        git_repo_url = ClaudeCode.Git.get_remote_url()

        session_ingress_url =
          if System.get_env("USER_TYPE") == "ant" do
            System.get_env("CLAUDE_BRIDGE_SESSION_INGRESS_URL") || base_url
          else
            base_url
          end

        worker_type =
          if ClaudeCode.Feature.enabled?("KAIROS") and ClaudeCode.Assistant.assistant_mode?() do
            "claude_code_assistant"
          else
            "claude_code"
          end

        ReplBridge.init_bridge_core(%{
          dir: ClaudeCode.Bootstrap.get_original_cwd(),
          machine_name: get_hostname(),
          branch: branch,
          git_repo_url: git_repo_url,
          title: title,
          base_url: base_url,
          session_ingress_url: session_ingress_url,
          worker_type: worker_type,
          get_access_token: &Config.get_bridge_access_token/0,
          create_session: fn opts ->
            CreateSession.create_bridge_session(Map.merge(opts, %{
              events: [],
              base_url: base_url,
              get_access_token: &Config.get_bridge_access_token/0
            }))
          end,
          archive_session: fn session_id ->
            Task.start(fn ->
              case CreateSession.archive_bridge_session(session_id, %{
                     base_url: base_url,
                     get_access_token: &Config.get_bridge_access_token/0,
                     timeout_ms: 1_500
                   }) do
                {:ok, _} -> :ok
                {:error, reason} ->
                  Logger.error(
                    "[bridge:repl] archiveBridgeSession threw: #{inspect(reason)}"
                  )
              end
            end)
          end,
          get_current_title: fn ->
            ClaudeCode.SessionStorage.get_current_session_title(ClaudeCode.Bootstrap.get_session_id()) || title
          end,
          on_user_message: on_user_message,
          to_sdk_messages: &ClaudeCode.Messages.to_sdk_messages/1,
          on_auth_401: &ClaudeCode.Auth.handle_oauth_401_error/1,
          get_poll_interval_config: &PollConfig.get/0,
          initial_history_cap: initial_history_cap,
          initial_messages: Map.get(options, :initial_messages),
          previously_flushed_uuids: Map.get(options, :previously_flushed_uuids),
          on_inbound_message: Map.get(options, :on_inbound_message),
          on_permission_response: Map.get(options, :on_permission_response),
          on_interrupt: Map.get(options, :on_interrupt),
          on_set_model: Map.get(options, :on_set_model),
          on_set_max_thinking_tokens: Map.get(options, :on_set_max_thinking_tokens),
          on_set_permission_mode: Map.get(options, :on_set_permission_mode),
          on_state_change: Map.get(options, :on_state_change),
          perpetual: Map.get(options, :perpetual, false)
        })
    end
  end

  # Derive initial title from options and session storage
  defp derive_initial_title(options) do
    case Map.get(options, :initial_name) do
      name when is_binary(name) and byte_size(name) > 0 ->
        {name, true, true}

      _ ->
        session_id = ClaudeCode.Bootstrap.get_session_id()
        custom_title = if session_id, do: ClaudeCode.SessionStorage.get_current_session_title(session_id)

        if custom_title do
          {custom_title, true, true}
        else
          initial_messages = Map.get(options, :initial_messages, [])
          title_from_messages = derive_title_from_messages(initial_messages)

          if title_from_messages do
            {title_from_messages, true, false}
          else
            {"remote-control-#{ClaudeCode.Words.generate_short_word_slug()}", false, false}
          end
        end
    end
  end

  # Find the last meaningful user message and derive a title from it
  defp derive_title_from_messages([]), do: nil

  defp derive_title_from_messages(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn msg ->
      if eligible_title_message?(msg) do
        raw_content = ClaudeCode.Messages.get_content_text(msg["message"]["content"])

        if raw_content && raw_content != "" do
          derive_title(raw_content)
        end
      end
    end)
  end

  defp eligible_title_message?(msg) do
    msg["type"] == "user" and
      not msg["isMeta"] and
      not msg["toolUseResult"] and
      not msg["isCompactSummary"] and
      not synthetic_message?(msg) and
      (is_nil(msg["origin"]) or msg["origin"]["kind"] == "human")
  end

  defp synthetic_message?(msg) do
    ClaudeCode.Messages.synthetic_message?(msg)
  end

  # Handle user message for title derivation (fires on each title-worthy message)
  defp handle_user_message(text, bridge_session_id, um_agent, options, base_url) do
    state = Agent.get(um_agent, & &1)

    # Skip if title is explicit or session storage has a /rename title
    if state.has_explicit_title or
         ClaudeCode.SessionStorage.get_current_session_title(ClaudeCode.Bootstrap.get_session_id()) do
      Agent.update(um_agent, &%{&1 | has_explicit_title: true})
      true
    else
      # Reset count if session ID changed (v1 env-lost creates new session)
      state =
        if state.last_bridge_session_id && state.last_bridge_session_id != bridge_session_id do
          Agent.update(um_agent, &%{&1 | count: 0})
          Agent.get(um_agent, & &1)
        else
          state
        end

      Agent.update(um_agent, fn s ->
        %{s | last_bridge_session_id: bridge_session_id, count: s.count + 1}
      end)

      new_count = Agent.get(um_agent, & &1.count)

      cond do
        new_count == 1 and not state.has_title ->
          # Count 1: derive placeholder immediately, then fire async Haiku generation
          if placeholder = derive_title(text) do
            patch_title(placeholder, bridge_session_id, new_count, um_agent, base_url)
          end

          gen_seq = Agent.get(um_agent, & &1.gen_seq + 1)
          Agent.update(um_agent, &%{&1 | gen_seq: gen_seq})

          Task.start(fn ->
            generate_and_patch(text, bridge_session_id, gen_seq, um_agent, options, base_url)
          end)

          false

        new_count == 3 ->
          # Count 3: re-generate from full conversation context
          gen_seq = Agent.get(um_agent, & &1.gen_seq + 1)
          Agent.update(um_agent, &%{&1 | gen_seq: gen_seq})

          input =
            case Map.get(options, :get_messages) do
              nil ->
                text

              get_messages ->
                msgs = get_messages.()
                ClaudeCode.Messages.extract_conversation_text(
                  ClaudeCode.Messages.get_messages_after_compact_boundary(msgs)
                )
            end

          Task.start(fn ->
            generate_and_patch(input, bridge_session_id, gen_seq, um_agent, options, base_url)
          end)

          true

        true ->
          new_count >= 3
      end
    end
  end

  defp patch_title(derived, bridge_session_id, at_count, um_agent, base_url) do
    Agent.update(um_agent, fn s -> %{s | title: derived, has_title: true} end)

    Logger.debug("[bridge:repl] derived title from message #{at_count}: #{derived}")

    Task.start(fn ->
      CreateSession.update_bridge_session_title(bridge_session_id, derived, %{
        base_url: base_url,
        get_access_token: &Config.get_bridge_access_token/0
      })
    end)
  end

  defp generate_and_patch(input, bridge_session_id, gen, um_agent, _options, base_url) do
    case ClaudeCode.SessionTitle.generate_session_title(input, 15_000) do
      {:ok, generated} when is_binary(generated) and byte_size(generated) > 0 ->
        state = Agent.get(um_agent, & &1)
        current_title = ClaudeCode.SessionStorage.get_current_session_title(ClaudeCode.Bootstrap.get_session_id())

        if gen == state.gen_seq and
             state.last_bridge_session_id == bridge_session_id and
             is_nil(current_title) do
          patch_title(generated, bridge_session_id, state.count, um_agent, base_url)
        end

      _ ->
        :ok
    end
  end

  # Check OAuth cross-process backoff and proactive refresh
  defp check_oauth_backoff_and_refresh(_on_state_change) do
    # Check cross-process backoff
    cfg = ClaudeCode.Config.get_global_config()

    tokens = ClaudeCode.Auth.get_claude_ai_oauth_tokens()

    backoff_active =
      cfg[:bridge_oauth_dead_expires_at] != nil and
        (cfg[:bridge_oauth_dead_fail_count] || 0) >= 3 and
        tokens[:expires_at] == cfg[:bridge_oauth_dead_expires_at]

    if backoff_active do
      Logger.debug(
        "[bridge:repl] Skipping: cross-process backoff (dead token seen #{cfg[:bridge_oauth_dead_fail_count]} times)"
      )

      :skip
    else
      # Proactively refresh if expired
      ClaudeCode.Auth.check_and_refresh_oauth_token_if_needed()

      # Check if still expired post-refresh
      tokens = ClaudeCode.Auth.get_claude_ai_oauth_tokens()

      if tokens && tokens[:expires_at] && tokens[:expires_at] <= System.system_time(:millisecond) do
        Logger.debug(
          "[bridge:repl] Skipping: OAuth token expired and refresh failed (re-login required)"
        )

        dead_expires_at = tokens[:expires_at]
        current_count = cfg[:bridge_oauth_dead_fail_count] || 0

        new_count =
          if cfg[:bridge_oauth_dead_expires_at] == dead_expires_at,
            do: current_count + 1,
            else: 1

        ClaudeCode.Config.save_global_config(fn c ->
          Map.merge(c, %{
            bridge_oauth_dead_expires_at: dead_expires_at,
            bridge_oauth_dead_fail_count: new_count
          })
        end)

        :skip
      else
        :continue
      end
    end
  end

  @doc """
  Quick placeholder title: strip display tags, take the first sentence,
  collapse whitespace, truncate to 50 chars.

  Returns `nil` if the result is empty (e.g. message was only a tag).
  Replaced by `generate_session_title/2` once the async generation completes.
  """
  @spec derive_title(String.t()) :: String.t() | nil
  def derive_title(raw) when is_binary(raw) do
    # Strip display tags like <ide_opened_file>, <session-start-hook>
    clean = ClaudeCode.DisplayTags.strip_display_tags_allow_empty(raw)

    # First sentence is usually the intent
    first_sentence =
      case Regex.run(~r/^(.*?[.!?])\s/s, clean) do
        [_, sentence] -> sentence
        _ -> clean
      end

    # Collapse whitespace — titles are single-line
    flat = first_sentence |> String.replace(~r/\s+/, " ") |> String.trim()

    if flat == "" do
      nil
    else
      if String.length(flat) > @title_max_len do
        String.slice(flat, 0, @title_max_len - 1) <> "\u2026"
      else
        flat
      end
    end
  end

  defp current_version do
    Application.spec(:claude_code, :vsn) |> to_string()
  end

  defp get_hostname do
    :inet.gethostname()
    |> elem(1)
    |> to_string()
  end

  # return/1 macro defined at top of module (must precede first use)
end
