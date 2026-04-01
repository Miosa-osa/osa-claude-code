defmodule ClaudeCode.Hooks.SessionHooks do
  @moduledoc """
  Session lifecycle hooks.

  Ports the following TypeScript hooks:
  - useAfterFirstRender.ts — startup timing measurement / early exit
  - useApiKeyVerification.ts — API key status and re-verification
  - useAssistantHistory.ts — paginated remote session history loading
  - useRemoteSession.ts — remote session WebSocket bridge
  - useSSHSession.ts — SSH-based remote session integration
  - useDirectConnect.ts — direct WebSocket connection to remote agent
  - useSessionBackgrounding.ts — Ctrl+B background/foreground session management
  - useTeleportResume.tsx — session teleport/resume logic
  - useAwaySummary.ts — "while you were away" summary after 5-minute blur

  In Elixir these translate to:
  - State stored in `ClaudeCode.State.Store` (AppState GenServer)
  - PubSub topics published by `ClaudeCode.Session`
  - Plain functions replacing useCallback/useMemo pure computations
  """

  require Logger

  alias ClaudeCode.State.Store
  alias ClaudeCode.Services.ApiClient

  @pubsub ClaudeCode.PubSub
  @away_blur_delay_ms 5 * 60_000

  # ---------------------------------------------------------------------------
  # useAfterFirstRender — startup timing
  # ---------------------------------------------------------------------------

  @doc """
  Logs startup time to stderr when `USER_TYPE=ant` and
  `CLAUDE_CODE_EXIT_AFTER_FIRST_RENDER` is truthy, then exits.
  Called once on application init in non-interactive CI mode.

  Replaces: useAfterFirstRender.ts
  """
  @spec check_first_render_exit() :: :ok
  def check_first_render_exit do
    if System.get_env("USER_TYPE") == "ant" and
         truthy_env?("CLAUDE_CODE_EXIT_AFTER_FIRST_RENDER") do
      uptime_ms = :erlang.system_time(:millisecond) - startup_time_ms()
      IO.write(:stderr, "\nStartup time: #{uptime_ms}ms\n")
      System.stop(0)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # useApiKeyVerification — API key status
  # ---------------------------------------------------------------------------

  @type verification_status :: :loading | :valid | :invalid | :missing | :error

  @type api_key_verification_result :: %{
          status: verification_status(),
          error: Exception.t() | nil
        }

  @doc """
  Returns the current API key verification status.

  Mirrors the initial state computation from useApiKeyVerification.ts:
  - :valid  — auth disabled OR Claude AI subscriber
  - :missing — no key and no apiKeyHelper configured
  - :loading — key or apiKeyHelper configured but not yet verified

  Replaces: useApiKeyVerification.ts
  """
  @spec get_api_key_status() :: api_key_verification_result()
  def get_api_key_status do
    cond do
      not anthropic_auth_enabled?() or claude_ai_subscriber?() ->
        %{status: :valid, error: nil}

      has_api_key_or_helper?() ->
        %{status: :loading, error: nil}

      true ->
        %{status: :missing, error: nil}
    end
  end

  @doc """
  Verifies the API key against the Anthropic API.
  Returns updated status and any error.

  Replaces: reverify() callback from useApiKeyVerification.ts
  """
  @spec reverify_api_key() :: api_key_verification_result()
  def reverify_api_key do
    api_key = get_anthropic_api_key()

    if is_nil(api_key) or api_key == "" do
      %{status: :missing, error: nil}
    else
      case ApiClient.verify_api_key(api_key) do
        :ok -> %{status: :valid, error: nil}
        {:error, :unauthorized} -> %{status: :invalid, error: nil}
        {:error, reason} -> %{status: :error, error: reason}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # useAwaySummary — "while you were away" summary
  # ---------------------------------------------------------------------------

  @doc """
  Schedules an away summary generation after the terminal has been blurred for
  5 minutes with no active loading. The summary is injected into the session
  message list via PubSub.

  Replaces: useAwaySummary.ts
  """
  @spec schedule_away_summary(session_id :: String.t(), is_loading :: boolean()) :: :ok
  def schedule_away_summary(session_id, is_loading) when not is_loading do
    Process.send_after(
      self(),
      {:away_summary_timer, session_id},
      @away_blur_delay_ms
    )

    :ok
  end

  def schedule_away_summary(_session_id, _is_loading), do: :ok

  @doc """
  Cancels any pending away summary timer for the session.
  Call this when the terminal is focused again or a turn starts.

  Replaces: timer cleanup in useAwaySummary.ts
  """
  @spec cancel_away_summary(timer_ref :: reference() | nil) :: :ok
  def cancel_away_summary(nil), do: :ok

  def cancel_away_summary(timer_ref) do
    Process.cancel_timer(timer_ref)
    :ok
  end

  @doc """
  Returns true if the message list already has an away_summary since the last
  user turn. Prevents duplicate summaries.

  Replaces: hasSummarySinceLastUserTurn() from useAwaySummary.ts
  """
  @spec has_summary_since_last_user_turn?(messages :: [map()]) :: boolean()
  def has_summary_since_last_user_turn?(messages) do
    messages
    |> Enum.reverse()
    |> Enum.reduce_while(false, fn
      %{type: "user", is_meta: false, is_compact_summary: false}, _acc ->
        {:halt, false}

      %{type: "system", subtype: "away_summary"}, _acc ->
        {:halt, true}

      _other, acc ->
        {:cont, acc}
    end)
  end

  # ---------------------------------------------------------------------------
  # useSessionBackgrounding — background/foreground sessions
  # ---------------------------------------------------------------------------

  @doc """
  Handles session backgrounding (equivalent to Ctrl+B).
  When a task is foregrounded, syncs its messages back to the main view then
  re-backgrounds it.

  Replaces: useSessionBackgrounding.ts
  """
  @spec handle_background_session(session_id :: String.t()) ::
          :ok | {:error, :no_active_session}
  def handle_background_session(session_id) do
    case Store.get_state(session_id) do
      %{foregrounded_task_id: nil} ->
        # No foreground task — background the current query
        Phoenix.PubSub.broadcast(@pubsub, "session:#{session_id}", :background_query)
        :ok

      %{foregrounded_task_id: task_id} when is_binary(task_id) ->
        Phoenix.PubSub.broadcast(
          @pubsub,
          "session:#{session_id}",
          {:re_background_task, task_id}
        )

        :ok

      _ ->
        {:error, :no_active_session}
    end
  end

  # ---------------------------------------------------------------------------
  # useTeleportResume — session resume via teleport
  # ---------------------------------------------------------------------------

  @type teleport_resume_error :: %{
          message: String.t(),
          formatted_message: String.t() | nil,
          is_operation_error: boolean()
        }

  @type teleport_source :: :cli_arg | :local_command

  @doc """
  Attempts to resume a teleported session by ID.
  Returns {:ok, result} or {:error, teleport_resume_error()}.

  Replaces: useTeleportResume.tsx
  """
  @spec teleport_resume(session_id :: String.t(), source :: teleport_source()) ::
          {:ok, map()} | {:error, teleport_resume_error()}
  def teleport_resume(session_id, source) do
    Logger.debug("Teleport resume", session_id: session_id, source: source)

    case ClaudeCode.Utils.Teleport.resume_session(session_id) do
      {:ok, result} ->
        {:ok, result}

      {:error, %{type: :operation_error} = err} ->
        {:error,
         %{
           message: Exception.message(err),
           formatted_message: Map.get(err, :formatted_message),
           is_operation_error: true
         }}

      {:error, reason} ->
        {:error, %{message: inspect(reason), formatted_message: nil, is_operation_error: false}}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp truthy_env?(name) do
    val = System.get_env(name, "")
    val not in ["", "0", "false", "no"]
  end

  defp anthropic_auth_enabled? do
    System.get_env("ANTHROPIC_AUTH_ENABLED", "true") not in ["0", "false", "no"]
  end

  defp claude_ai_subscriber? do
    case Store.get_global_state() do
      %{subscription_type: type} when type in ["pro", "max", "team"] -> true
      _ -> false
    end
  end

  defp has_api_key_or_helper? do
    System.get_env("ANTHROPIC_API_KEY", "") != "" or
      System.get_env("CLAUDE_CODE_API_KEY_HELPER", "") != ""
  end

  defp get_anthropic_api_key do
    System.get_env("ANTHROPIC_API_KEY")
  end

  defp startup_time_ms do
    Application.get_env(:claude_code, :startup_time_ms, 0)
  end
end
