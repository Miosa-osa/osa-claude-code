defmodule ClaudeCode.Hooks.NotificationHooks do
  @moduledoc """
  Startup and runtime notification hooks.

  Ports the following TypeScript hooks:
  - notifs/useStartupNotification.ts — once-on-mount notification base
  - notifs/useAutoModeUnavailableNotification.ts — auto-mode unavailability
  - notifs/useCanSwitchToExistingSubscription.tsx — subscription switch hint
  - notifs/useDeprecationWarningNotification.tsx — model deprecation banner
  - notifs/useFastModeNotification.tsx — fast mode cooldown banners
  - notifs/useIDEStatusIndicator.tsx — IDE connection status in notification bar
  - notifs/useInstallMessages.tsx — native installer messages
  - notifs/useLspInitializationNotification.tsx — LSP server error notifications
  - notifs/useMcpConnectivityStatus.tsx — MCP server connectivity status
  - notifs/useModelMigrationNotifications.tsx — one-time model migration banners
  - notifs/useNpmDeprecationNotification.tsx — npm deprecation warning
  - notifs/usePluginAutoupdateNotification.tsx — plugin auto-update notifications
  - notifs/usePluginInstallationStatus.tsx — plugin install failure notifications
  - notifs/useRateLimitWarningNotification.tsx — rate limit warnings
  - notifs/useSettingsErrors.tsx — settings validation error notifications
  - notifs/useTeammateShutdownNotification.ts — agent spawn/shutdown notifications
  - useIssueFlagBanner.ts — friction/issue detection banner
  - useOfficialMarketplaceNotification.tsx — marketplace auto-install notifications
  - useUpdateNotification.ts — version update available banner
  - useLspPluginRecommendation.tsx — LSP plugin recommendations
  - usePluginRecommendationBase.tsx — shared plugin recommendation state machine
  - useClaudeCodeHintRecommendation.tsx — claude-code-hint plugin recommendation
  - useChromeExtensionNotification.tsx — Claude in Chrome extension notification

  In Elixir:
  - Notifications are stored in `ClaudeCode.State.AppState.notifications`
  - `add_notification/2` and `remove_notification/2` update AppState via Store
  - One-shot "startup" notifications use a registry of run-once keys stored
    in application memory (`:persistent_term` or ETS)
  - PubSub broadcasts to subscribers when the notification list changes
  """

  require Logger

  alias ClaudeCode.State.Store

  @pubsub ClaudeCode.PubSub
  @startup_run_keys :claude_code_startup_notification_run_keys

  # ---------------------------------------------------------------------------
  # Notification type
  # ---------------------------------------------------------------------------

  @type priority :: :low | :medium | :high | :immediate

  @type notification :: %{
          key: String.t(),
          text: String.t() | nil,
          color: String.t() | nil,
          priority: priority(),
          timeout_ms: non_neg_integer() | nil
        }

  # ---------------------------------------------------------------------------
  # useStartupNotification base
  # ---------------------------------------------------------------------------

  @doc """
  Runs `compute_fn/0` once per process lifetime (keyed by `key`).
  If it returns a notification map or list of maps, publishes them.
  Skips when running in remote mode.

  Replaces: useStartupNotification.ts
  """
  @spec run_startup_notification(
          session_id :: String.t(),
          key :: String.t(),
          compute_fn :: (() -> notification() | [notification()] | nil)
        ) :: :ok
  def run_startup_notification(session_id, key, compute_fn) do
    if remote_mode?() or already_ran?(key) do
      :ok
    else
      mark_ran(key)

      case safe_call(compute_fn) do
        nil ->
          :ok

        notif when is_map(notif) ->
          add_notification(session_id, notif)

        notifs when is_list(notifs) ->
          Enum.each(notifs, &add_notification(session_id, &1))
      end

      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Core notification management
  # ---------------------------------------------------------------------------

  @doc """
  Adds a notification to the session's notification list.
  Broadcasts `:notifications_updated` on PubSub.

  Replaces: addNotification() from useNotifications context.
  """
  @spec add_notification(session_id :: String.t(), notification :: notification()) :: :ok
  def add_notification(session_id, notification) do
    Store.update_state(session_id, fn state ->
      existing = Map.get(state, :notifications, [])

      # Apply fold function if provided (e.g. teammate spawn coalescing)
      updated =
        case find_existing(existing, notification.key) do
          nil ->
            [notification | existing]

          existing_notif ->
            case Map.get(notification, :fold) do
              nil -> [notification | Enum.reject(existing, &(&1.key == notification.key))]
              fold_fn -> [fold_fn.(existing_notif, notification) | Enum.reject(existing, &(&1.key == notification.key))]
            end
        end

      Map.put(state, :notifications, updated)
    end)

    Phoenix.PubSub.broadcast(@pubsub, "session:#{session_id}", :notifications_updated)
    :ok
  end

  @doc """
  Removes a notification by key.

  Replaces: removeNotification() from useNotifications context.
  """
  @spec remove_notification(session_id :: String.t(), key :: String.t()) :: :ok
  def remove_notification(session_id, key) do
    Store.update_state(session_id, fn state ->
      updated = Enum.reject(Map.get(state, :notifications, []), &(&1.key == key))
      Map.put(state, :notifications, updated)
    end)

    Phoenix.PubSub.broadcast(@pubsub, "session:#{session_id}", :notifications_updated)
    :ok
  end

  # ---------------------------------------------------------------------------
  # useIssueFlagBanner — friction detection
  # ---------------------------------------------------------------------------

  @external_command_patterns [
    ~r/\bcurl\b/,
    ~r/\bwget\b/,
    ~r/\bssh\b/,
    ~r/\bkubectl\b/,
    ~r/\bdocker\b/,
    ~r/\bgcloud\b/,
    ~r/\baws\b/,
    ~r/\bgit\s+push\b/,
    ~r/\bgit\s+pull\b/,
    ~r/\bgit\s+fetch\b/
  ]

  @friction_patterns [
    ~r/^no[,!]\s/i,
    ~r/\bthat'?s (wrong|incorrect|not (what|right|correct))\b/i,
    ~r/\bnot what I (asked|wanted|meant|said)\b/i,
    ~r/\bI (said|asked|wanted|told you|already said)\b/i
  ]

  @doc """
  Determines whether a banner should be shown based on message friction signals.
  Returns `:show` or `:hide`.

  Replaces: useIssueFlagBanner.ts
  """
  @spec check_issue_flag_banner(messages :: [map()]) :: :show | :hide
  def check_issue_flag_banner(messages) do
    recent_user_texts =
      messages
      |> Enum.reverse()
      |> Enum.take(5)
      |> Enum.filter(&(&1.type == "user"))
      |> Enum.map(&get_user_message_text/1)
      |> Enum.filter(&(&1 != ""))

    has_external = Enum.any?(recent_user_texts, fn text ->
      Enum.any?(@external_command_patterns, &Regex.match?(&1, text))
    end)

    has_friction = Enum.any?(recent_user_texts, fn text ->
      Enum.any?(@friction_patterns, &Regex.match?(&1, text))
    end)

    if has_external or has_friction, do: :show, else: :hide
  end

  # ---------------------------------------------------------------------------
  # useTeammateShutdownNotification — agent spawn counting
  # ---------------------------------------------------------------------------

  @doc """
  Builds a coalesced "N agent(s) spawned" notification.
  The `fold` function merges repeated spawn events into one notification
  with an incrementing count.

  Replaces: useTeammateShutdownNotification.ts / makeSpawnNotif() / foldSpawn()
  """
  @spec make_spawn_notification(count :: pos_integer()) :: notification()
  def make_spawn_notification(1) do
    %{
      key: "teammate-spawn",
      text: "1 agent spawned",
      color: nil,
      priority: :low,
      timeout_ms: 5_000,
      fold: &fold_spawn/2
    }
  end

  def make_spawn_notification(n) do
    %{
      key: "teammate-spawn",
      text: "#{n} agents spawned",
      color: nil,
      priority: :low,
      timeout_ms: 5_000,
      fold: &fold_spawn/2
    }
  end

  defp fold_spawn(acc, _incoming) do
    count = parse_spawn_count(acc.text) + 1
    make_spawn_notification(count)
  end

  defp parse_spawn_count(text) do
    case Regex.run(~r/^(\d+)/, text || "") do
      [_, n] -> String.to_integer(n)
      _ -> 1
    end
  end

  # ---------------------------------------------------------------------------
  # useModelMigrationNotifications — model migration banners
  # ---------------------------------------------------------------------------

  @migration_window_ms 3_000

  @doc """
  Returns a list of notifications for any recent (within 3s) model migrations
  recorded in global config timestamps.

  Replaces: useModelMigrationNotifications.tsx
  """
  @spec check_model_migration_notifications(config :: map()) :: [notification()]
  def check_model_migration_notifications(config) do
    now_ms = System.system_time(:millisecond)

    [
      maybe_sonnet_46_migration(config, now_ms),
      maybe_opus_pro_migration(config, now_ms)
    ]
    |> Enum.filter(&(&1 != nil))
  end

  defp maybe_sonnet_46_migration(%{sonnet45_to46_migration_timestamp: ts}, now_ms)
       when is_integer(ts) and now_ms - ts <= @migration_window_ms do
    %{
      key: "sonnet-46-update",
      text: "Model updated to Sonnet 4.6",
      color: "suggestion",
      priority: :high,
      timeout_ms: 3_000
    }
  end

  defp maybe_sonnet_46_migration(_, _), do: nil

  defp maybe_opus_pro_migration(config, now_ms) do
    legacy = Map.get(config, :legacy_opus_migration_timestamp)
    opus_pro = Map.get(config, :opus_pro_migration_timestamp)
    ts = legacy || opus_pro

    if is_integer(ts) and now_ms - ts <= @migration_window_ms do
      text =
        if legacy do
          "Model updated to Opus 4.6 · Set CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP=1 to opt out"
        else
          "Model updated to Opus 4.6"
        end

      %{
        key: "opus-pro-update",
        text: text,
        color: "suggestion",
        priority: :high,
        timeout_ms: 3_000
      }
    else
      nil
    end
  end

  # ---------------------------------------------------------------------------
  # useRateLimitWarningNotification — rate limit status
  # ---------------------------------------------------------------------------

  @doc """
  Returns a rate-limit warning notification if applicable, otherwise nil.

  Replaces: useRateLimitWarningNotification.tsx
  """
  @spec check_rate_limit_notification(
          model :: String.t(),
          limits :: map()
        ) :: notification() | nil
  def check_rate_limit_notification(model, limits) do
    case ClaudeCode.Services.ClaudeAiLimits.get_rate_limit_warning(model, limits) do
      nil ->
        nil

      warning_text ->
        %{
          key: "rate-limit-warning",
          text: warning_text,
          color: "warning",
          priority: :high,
          timeout_ms: nil
        }
    end
  end

  # ---------------------------------------------------------------------------
  # Plugin recommendation base — usePluginRecommendationBase
  # ---------------------------------------------------------------------------

  @type recommendation_state :: %{
          recommendation: map() | nil,
          is_checking: boolean()
        }

  @doc """
  Returns initial plugin recommendation state.

  Replaces: usePluginRecommendationBase initial state
  """
  @spec new_recommendation_state() :: recommendation_state()
  def new_recommendation_state do
    %{recommendation: nil, is_checking: false}
  end

  @doc """
  Tries to resolve a plugin recommendation by calling `resolve_fn/0`.
  Guards against remote mode, in-flight checks, and already-active recommendations.

  Returns `{:ok, recommendation}` or `{:skip, reason}`.

  Replaces: tryResolve() gate from usePluginRecommendationBase.tsx
  """
  @spec try_resolve_recommendation(
          state :: recommendation_state(),
          resolve_fn :: (() -> map() | nil)
        ) :: {:ok, map()} | {:skip, :remote | :in_flight | :already_showing | :nil_result}
  def try_resolve_recommendation(%{is_checking: true}, _), do: {:skip, :in_flight}
  def try_resolve_recommendation(%{recommendation: r}, _) when not is_nil(r), do: {:skip, :already_showing}

  def try_resolve_recommendation(_, resolve_fn) do
    if remote_mode?() do
      {:skip, :remote}
    else
      case safe_call(resolve_fn) do
        nil -> {:skip, :nil_result}
        recommendation -> {:ok, recommendation}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp remote_mode? do
    System.get_env("CLAUDE_CODE_REMOTE_MODE") in ["1", "true", "yes"]
  end

  defp already_ran?(key) do
    table = get_or_create_table()
    :ets.member(table, key)
  end

  defp mark_ran(key) do
    table = get_or_create_table()
    :ets.insert(table, {key, true})
  end

  defp get_or_create_table do
    case :ets.whereis(@startup_run_keys) do
      :undefined ->
        :ets.new(@startup_run_keys, [:named_table, :public, :set])

      tid ->
        tid
    end
  end

  defp safe_call(fun) do
    fun.()
  rescue
    err ->
      Logger.error("Notification compute error: #{inspect(err)}")
      nil
  end

  defp find_existing(notifications, key) do
    Enum.find(notifications, &(&1.key == key))
  end

  defp get_user_message_text(%{content: content}) when is_list(content) do
    content
    |> Enum.filter(&(&1[:type] == "text"))
    |> Enum.map_join(" ", & &1[:text])
  end

  defp get_user_message_text(%{content: text}) when is_binary(text), do: text
  defp get_user_message_text(_), do: ""
end
