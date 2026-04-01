defmodule ClaudeCode.Hooks.ModelHooks do
  @moduledoc """
  Model selection, settings, and dynamic config hooks.

  Ports the following TypeScript hooks:
  - useMainLoopModel.ts — resolves the active model name (respects overrides + GrowthBook)
  - useSettings.ts — reactive access to settings from AppState
  - useSettingsChange.ts — subscribes to settings file changes on disk
  - useDynamicConfig.ts — watches remote dynamic config (feature flags, limits)
  - useVoiceEnabled.ts — computes whether voice mode is active (intent + auth + kill-switch)

  In Elixir:
  - Model resolution is a pure function in `ClaudeCode.Utils.Model`
  - Settings are held in `ClaudeCode.State.AppState.settings`
  - Settings file changes are watched via `ClaudeCode.Utils.Settings.ChangeDetector`
  - Dynamic config is polled by `ClaudeCode.Services.DynamicConfig`
  - Voice feature state is computed from AppState
  """

  require Logger

  alias ClaudeCode.State.Store

  @pubsub ClaudeCode.PubSub

  # ---------------------------------------------------------------------------
  # useMainLoopModel — active model resolution
  # ---------------------------------------------------------------------------

  @doc """
  Returns the fully-resolved model name for the current session.

  Respects (in priority order):
  1. Session-level model override (`main_loop_model_for_session`)
  2. User-configured model (`main_loop_model`)
  3. Default model from settings

  Then runs the result through `parseUserSpecifiedModel` to expand aliases
  (e.g. "sonnet" -> "claude-sonnet-4-6") using the current GrowthBook
  remote-eval values.

  Replaces: useMainLoopModel.ts
  """
  @spec get_main_loop_model(app_state :: map()) :: String.t()
  def get_main_loop_model(app_state) do
    raw =
      app_state[:main_loop_model_for_session] ||
        app_state[:main_loop_model] ||
        get_default_main_loop_model_setting()

    ClaudeCode.Utils.Model.parse_user_specified_model(raw)
  end

  @doc """
  Returns the default model from settings or application config.

  Replaces: getDefaultMainLoopModelSetting() from useMainLoopModel.ts
  """
  @spec get_default_main_loop_model_setting() :: String.t()
  def get_default_main_loop_model_setting do
    Application.get_env(:claude_code, :default_model, "claude-sonnet-4-6")
  end

  # ---------------------------------------------------------------------------
  # useSettings — reactive settings access
  # ---------------------------------------------------------------------------

  @doc """
  Returns the current settings from AppState for the given session.

  Replaces: useSettings.ts
  """
  @spec get_settings(session_id :: String.t()) :: map()
  def get_settings(session_id) do
    state = Store.get_state(session_id)
    Map.get(state, :settings, %{})
  end

  # ---------------------------------------------------------------------------
  # useSettingsChange — settings file change subscription
  # ---------------------------------------------------------------------------

  @doc """
  Subscribes the calling process to settings change events for the given source.
  The caller will receive `{:settings_changed, source, settings}` messages.

  Replaces: useSettingsChange.ts
  """
  @spec subscribe_settings_changes(source :: :global | :project | :local) :: :ok
  def subscribe_settings_changes(source \\ :global) do
    Phoenix.PubSub.subscribe(@pubsub, "settings_changed:#{source}")
  end

  @doc """
  Broadcasts a settings change event. Called by ChangeDetector when files change.

  Replaces: settingsChangeDetector.fanOut() from useSettingsChange.ts
  """
  @spec broadcast_settings_changed(source :: atom(), settings :: map()) :: :ok
  def broadcast_settings_changed(source, settings) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      "settings_changed:#{source}",
      {:settings_changed, source, settings}
    )
  end

  # ---------------------------------------------------------------------------
  # useDynamicConfig — remote dynamic config
  # ---------------------------------------------------------------------------

  @doc """
  Returns the current dynamic config (remote feature flags, rate limits, etc.)
  from the application environment / GrowthBook cache.

  Replaces: useDynamicConfig.ts
  """
  @spec get_dynamic_config() :: map()
  def get_dynamic_config do
    ClaudeCode.Services.GrowthBook.get_cached_feature_values()
  end

  @doc """
  Subscribes to GrowthBook refresh events.
  The caller receives `:growthbook_refreshed` messages on each refresh.

  Replaces: onGrowthBookRefresh() subscription from useMainLoopModel.ts / useDynamicConfig.ts
  """
  @spec subscribe_growthbook_refresh() :: :ok
  def subscribe_growthbook_refresh do
    Phoenix.PubSub.subscribe(@pubsub, "growthbook:refresh")
  end

  # ---------------------------------------------------------------------------
  # useVoiceEnabled — voice feature gate
  # ---------------------------------------------------------------------------

  @doc """
  Returns whether voice mode is available for the current session.

  Combines:
  - User intent: `settings.voice_enabled == true`
  - Auth: has valid Claude.ai OAuth tokens with voice scope
  - Kill switch: GrowthBook `voice_mode_enabled` flag

  Replaces: useVoiceEnabled.ts
  """
  @spec voice_enabled?(app_state :: map()) :: boolean()
  def voice_enabled?(app_state) do
    user_intent = get_in(app_state, [:settings, :voice_enabled]) == true
    auth_version = Map.get(app_state, :auth_version, 0)

    user_intent and
      has_voice_auth?(auth_version) and
      voice_growthbook_enabled?()
  end

  defp has_voice_auth?(_auth_version) do
    # Check if Claude.ai OAuth tokens with voice scope exist
    case ClaudeCode.Services.Auth.get_claude_ai_oauth_tokens() do
      {:ok, tokens} -> Map.get(tokens, :voice_scope, false)
      _ -> false
    end
  end

  defp voice_growthbook_enabled? do
    ClaudeCode.Services.GrowthBook.get_feature_value("voice_mode_enabled", false)
  end
end
