defmodule ClaudeCode.Commands.Ultraplan do
  @moduledoc """
  /ultraplan command — advanced multi-agent plan mode running on Claude Code
  on the Web (CCR).

  Ported from: src/commands/ultraplan.tsx

  ## What it does

  1. **Eligibility check** — verifies the user meets all preconditions:
     valid Anthropic auth, CCR feature enabled, etc.
  2. **Prompt building** — assembles an initial CCR user message from the
     Ultraplan system instructions (bundled as a text resource) and an
     optional seed plan from the local /plan file.
  3. **Teleport** — creates a remote CCR session via `teleportToRemote/1`
     with `permission_mode: :plan` and `ultraplan: true`. The remote session
     runs the most-capable model (Opus) and has access to the full codebase
     via the bundle.
  4. **Detached poll** — starts a background task that polls the remote
     session's `ExitPlanMode` event. When the poll resolves:
       - **remote** execution target: the web session is executing the plan.
         The local session receives a notification and does nothing else.
       - **teleport** execution target: the plan is sent back to the local
         CLI. A choice dialog (`ultraplan_pending_choice`) is mounted so the
         user can decide whether to execute the plan locally or in CCR.
  5. **Stop** — `stop/2` archives the remote session, kills the local task
     entry, and notifies the user.

  ## State fields (AppState)

  These fields are added to AppState for ultraplan lifecycle management:
    - `:ultraplan_session_url`     — URL of the active remote session.
    - `:ultraplan_launching`       — true while teleportToRemote is in flight.
    - `:ultraplan_pending_choice`  — `%{plan, session_id, task_id}` when the
                                     plan is ready for local execution.
    - `:ultraplan_launch_pending`  — `%{blurb}` when the pre-launch dialog is
                                     mounted (waiting for user confirmation).

  ## Usage

      /ultraplan                     — Show usage message
      /ultraplan <prompt>            — Launch an ultraplan session

  ## Model

  Uses `tengu_ultraplan_model` GrowthBook flag, falling back to
  `claude-opus-4-6-20251201` (the canonical first-party model ID).
  The provider-specific string from `getModelStrings()` (which may be a
  Bedrock ARN or Vertex ID) is intentionally NOT used — CCR runs against
  the first-party API.

  ## Terms URL

  `https://code.claude.com/docs/en/claude-code-on-the-web`
  """

  require Logger

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.State.AppState
  alias ClaudeCode.State.Store
  alias ClaudeCode.Tasks.TaskManager

  @ultraplan_timeout_ms 30 * 60 * 1000
  @ccr_terms_url "https://code.claude.com/docs/en/claude-code-on-the-web"
  @default_model "claude-opus-4-6-20251201"

  # Prompt instructions for the remote CCR session. In the TS source these
  # are read from a bundled `prompt.txt`; here we inline the key directives.
  @ultraplan_instructions """
  You are Claude Code running in Ultraplan mode. Your task is to produce a comprehensive,
  actionable implementation plan for the user's request.

  Instructions:
  1. Explore the codebase thoroughly before planning.
  2. Write a detailed plan covering all required changes, in order.
  3. For each step include: what to change, why, and any risks.
  4. When satisfied, exit plan mode to return the plan to the local session.

  The user's request follows.
  """

  @usage_message """
  Usage: /ultraplan \\<prompt\\>, or include "ultraplan" anywhere in your prompt

  Advanced multi-agent plan mode with our most powerful model (Opus). \
  Runs in Claude Code on the web. When the plan is ready, \
  you can execute it in the web session or send it back here. \
  Terminal stays free while the remote plans. \
  Requires /login.

  Terms: #{@ccr_terms_url}
  """

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Handle the /ultraplan command.

  `blurb` — the user prompt (everything after "/ultraplan"). May be empty.
  `seed_plan` — optional draft plan from the local /plan file to refine.

  Returns `{:ok, message}` — the message should be shown to the user as a
  system message. The actual launch happens detached (no awaiting).
  """
  @spec call(String.t(), String.t() | nil) :: {:ok, String.t()}
  def call(blurb \\ "", seed_plan \\ nil) do
    blurb = String.trim(blurb)

    if blurb == "" and is_nil(seed_plan) do
      {:ok, @usage_message}
    else
      launch(blurb, seed_plan)
    end
  end

  @doc """
  Stop a running ultraplan: archive the remote session, kill the local task,
  and clear all ultraplan AppState fields.

  Returns `:ok`.
  """
  @spec stop(task_id :: String.t(), session_id :: String.t()) :: :ok
  def stop(task_id, session_id) do
    # Kill the local task entry first (sets status = :killed which stops the
    # detached poll's shouldStop check).
    TaskManager.stop_task(task_id)

    # Archive the remote session (best-effort; halts the remote runner).
    archive_remote_session(session_id)

    # Clear all ultraplan state so a new session can be launched.
    Store.update(fn state ->
      state
      |> Map.drop([:ultraplan_session_url, :ultraplan_pending_choice, :ultraplan_launching])
    end)

    url = get_remote_session_url(session_id)

    enqueue_notification("Ultraplan stopped.\n\nSession: #{url}", :task_notification)
    enqueue_notification(
      "The user stopped the ultraplan session above. Do not respond to the stop notification \u2014 wait for their next message.",
      :task_notification,
      meta: true
    )

    :ok
  end

  @doc """
  Build the full CCR user message from instructions + optional seed plan + blurb.
  """
  @spec build_prompt(String.t(), String.t() | nil) :: String.t()
  def build_prompt(blurb, seed_plan \\ nil) do
    parts =
      if seed_plan do
        ["Here is a draft plan to refine:", "", seed_plan, ""]
      else
        []
      end

    parts = parts ++ [@ultraplan_instructions]
    parts = if blurb != "", do: parts ++ ["", blurb], else: parts

    Enum.join(parts, "\n")
  end

  @doc "The terms-of-service URL for Claude Code on the Web."
  @spec terms_url() :: String.t()
  def terms_url, do: @ccr_terms_url

  # ── Private: launch ───────────────────────────────────────────────────────

  defp launch(blurb, seed_plan) do
    app_state = Store.get()

    active_url = Map.get(app_state, :ultraplan_session_url)
    is_launching = Map.get(app_state, :ultraplan_launching, false)

    if active_url || is_launching do
      Analytics.log_event("tengu_ultraplan_create_failed", %{
        reason: if(active_url, do: "already_polling", else: "already_launching")
      })

      msg = build_already_active_message(active_url)
      {:ok, msg}
    else
      # Set launching flag synchronously to prevent duplicate launches.
      Store.update(fn state ->
        if Map.get(state, :ultraplan_launching), do: state, else: Map.put(state, :ultraplan_launching, true)
      end)

      # Fire-and-forget the actual launch.
      Task.start(fn -> do_launch_detached(blurb, seed_plan) end)

      {:ok, build_launch_message()}
    end
  end

  defp do_launch_detached(blurb, seed_plan) do
    session_id_ref = {:atomic, nil}

    try do
      model = get_ultraplan_model()

      # Check eligibility
      case check_remote_agent_eligibility() do
        {:error, errors} ->
          reasons = Enum.map_join(errors, "\n", &format_precondition_error/1)

          Analytics.log_event("tengu_ultraplan_create_failed", %{
            reason: "precondition",
            precondition_errors: Enum.map_join(errors, ",", & &1[:type])
          })

          enqueue_notification("ultraplan: cannot launch remote session \u2014\n#{reasons}", :task_notification)
          return()

        :ok ->
          nil
      end

      prompt = build_prompt(blurb, seed_plan)

      # Create remote session
      case teleport_to_remote(%{
             initial_message: prompt,
             description: if(blurb != "", do: blurb, else: "Refine local plan"),
             model: model,
             permission_mode: :plan,
             ultraplan: true,
             use_default_environment: true
           }) do
        nil ->
          Analytics.log_event("tengu_ultraplan_create_failed", %{reason: "teleport_null"})
          enqueue_notification("ultraplan: session creation failed. See --debug for details.", :task_notification)
          return()

        session ->
          :persistent_term.put(session_id_ref, session.id)

          url = get_remote_session_url(session.id)

          Store.update(fn state ->
            state
            |> Map.put(:ultraplan_session_url, url)
            |> Map.delete(:ultraplan_launching)
          end)

          Analytics.log_event("tengu_ultraplan_launched", %{
            has_seed_plan: not is_nil(seed_plan),
            model: model
          })

          # Register the task entry and start detached poll
          task_id = register_remote_agent_task(session, blurb)
          start_detached_poll(task_id, session.id, url)
      end
    rescue
      e ->
        Logger.error("[Ultraplan] Unexpected error: #{Exception.message(e)}")
        Analytics.log_event("tengu_ultraplan_create_failed", %{reason: "unexpected_error"})
        enqueue_notification("ultraplan: unexpected error \u2014 #{Exception.message(e)}", :task_notification)

        case :persistent_term.get(session_id_ref, nil) do
          nil -> :ok
          id -> archive_remote_session(id)
        end

        Store.update(fn state ->
          if Map.has_key?(state, :ultraplan_session_url),
            do: Map.delete(state, :ultraplan_session_url),
            else: state
        end)
    after
      Store.update(fn state ->
        if Map.get(state, :ultraplan_launching),
          do: Map.delete(state, :ultraplan_launching),
          else: state
      end)
    end
  end

  # Non-blocking: return from the function (simulates early return in async fn)
  defp return, do: :ok

  # ── Private: poll ─────────────────────────────────────────────────────────

  defp start_detached_poll(task_id, session_id, url) do
    started = System.monotonic_time(:millisecond)

    Task.start(fn ->
      try do
        result =
          poll_for_approved_exit_plan_mode(
            session_id,
            @ultraplan_timeout_ms,
            fn phase ->
              update_task_ultraplan_phase(task_id, phase)
            end,
            fn ->
              # shouldStop: task is no longer running
              case TaskManager.get_task(task_id) do
                {:ok, %{status: :running}} -> false
                _ -> true
              end
            end
          )

        duration_ms = System.monotonic_time(:millisecond) - started

        Analytics.log_event("tengu_ultraplan_approved", %{
          duration_ms: duration_ms,
          plan_length: byte_size(result.plan),
          reject_count: result.reject_count,
          execution_target: result.execution_target
        })

        handle_poll_result(task_id, session_id, url, result)
      rescue
        e ->
          # If the task was stopped, the poll erroring is expected.
          case TaskManager.get_task(task_id) do
            {:ok, %{status: :running}} ->
              duration_ms = System.monotonic_time(:millisecond) - started
              Analytics.log_event("tengu_ultraplan_failed", %{duration_ms: duration_ms})
              enqueue_notification("Ultraplan failed: #{Exception.message(e)}\n\nSession: #{url}", :task_notification)
              archive_remote_session(session_id)

              Store.update(fn state ->
                if Map.get(state, :ultraplan_session_url) == url,
                  do: Map.delete(state, :ultraplan_session_url),
                  else: state
              end)

              TaskManager.fail_task(task_id)

            _ ->
              :ok
          end
      end
    end)
  end

  defp handle_poll_result(task_id, _session_id, url, %{execution_target: "remote"}) do
    # User chose "execute in CCR" — the remote session is now coding.
    case TaskManager.get_task(task_id) do
      {:ok, %{status: :running}} ->
        TaskManager.complete_task(task_id)

        Store.update(fn state ->
          if Map.get(state, :ultraplan_session_url) == url,
            do: Map.delete(state, :ultraplan_session_url),
            else: state
        end)

        enqueue_notification(
          "Ultraplan approved \u2014 executing in Claude Code on the web. Follow along at: #{url}\n\n" <>
            "Results will land as a pull request when the remote session finishes. There is nothing to do here.",
          :task_notification
        )

      _ ->
        :ok
    end
  end

  defp handle_poll_result(task_id, session_id, _url, %{plan: plan}) do
    # Teleport path: set pendingChoice so the TUI mounts the choice dialog.
    Store.update(fn state ->
      case TaskManager.get_task(task_id) do
        {:ok, %{status: :running}} ->
          Map.put(state, :ultraplan_pending_choice, %{
            plan: plan,
            session_id: session_id,
            task_id: task_id
          })

        _ ->
          state
      end
    end)
  end

  # ── Private: helpers ──────────────────────────────────────────────────────

  defp update_task_ultraplan_phase(task_id, phase) do
    case TaskManager.get_task(task_id) do
      {:ok, %{status: :running} = task} ->
        current_phase = Map.get(task, :ultraplan_phase)
        next_phase = if phase == :running, do: nil, else: phase

        if current_phase != next_phase do
          TaskManager.update_task(task_id, %{ultraplan_phase: next_phase})
        end

      _ ->
        :ok
    end
  end

  defp get_ultraplan_model do
    case Application.get_env(:claude_code, :get_feature_value_fn) do
      f when is_function(f, 2) -> f.("tengu_ultraplan_model", @default_model)
      _ -> @default_model
    end
  end

  defp check_remote_agent_eligibility do
    case Application.get_env(:claude_code, :check_remote_agent_eligibility_fn) do
      f when is_function(f, 0) -> f.()
      _ -> {:error, [%{type: "not_configured", message: "Remote agent eligibility check not configured"}]}
    end
  end

  defp teleport_to_remote(opts) do
    case Application.get_env(:claude_code, :teleport_to_remote_fn) do
      f when is_function(f, 1) -> f.(opts)
      _ -> nil
    end
  end

  defp archive_remote_session(session_id) do
    case Application.get_env(:claude_code, :archive_remote_session_fn) do
      f when is_function(f, 1) ->
        case f.(session_id) do
          :ok -> :ok
          _ -> :ok
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp register_remote_agent_task(session, blurb) do
    case TaskManager.create_task(%{
           type: :remote_agent,
           remote_task_type: :ultraplan,
           session_id: session.id,
           description: blurb || "Ultraplan",
           command: blurb,
           status: :running
         }) do
      {:ok, id} -> id
      _ -> "ultraplan-#{session.id}"
    end
  end

  defp poll_for_approved_exit_plan_mode(session_id, timeout_ms, on_phase, should_stop) do
    case Application.get_env(:claude_code, :poll_for_approved_exit_plan_mode_fn) do
      f when is_function(f, 4) ->
        f.(session_id, timeout_ms, on_phase, should_stop)

      _ ->
        raise "poll_for_approved_exit_plan_mode not configured"
    end
  end

  defp get_remote_session_url(session_id) do
    base = System.get_env("SESSION_INGRESS_URL") || "https://code.claude.ai"
    "#{base}/sessions/#{session_id}"
  end

  defp enqueue_notification(message, mode, opts \\ []) do
    meta = Keyword.get(opts, :meta, false)

    notification = %{value: message, mode: mode}
    notification = if meta, do: Map.put(notification, :is_meta, true), else: notification

    case Application.get_env(:claude_code, :enqueue_notification_fn) do
      f when is_function(f, 1) -> f.(notification)
      _ -> Logger.info("[Ultraplan] Notification: #{message}")
    end
  end

  defp format_precondition_error(error) do
    case error[:type] do
      "not_logged_in" -> "Not logged in. Run /login to sign in."
      "plan_not_available" -> "Claude Code on the web is not available for your account."
      type when is_binary(type) -> type
      _ -> inspect(error)
    end
  end

  defp build_launch_message do
    "\u25C7 ultraplan\nStarting Claude Code on the web\u2026"
  end

  defp build_already_active_message(nil) do
    "ultraplan: already launching. Please wait for the session to start."
  end

  defp build_already_active_message(url) do
    "ultraplan: already polling. Open #{url} to check status, or wait for the plan to land here."
  end
end
