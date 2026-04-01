defmodule ClaudeCode.Commands.Voice do
  @moduledoc """
  /voice command — toggle voice (push-to-talk) mode.

  Ported from: src/commands/voice/voice.ts

  ## Toggle ON pre-flight checks

    1. Voice mode kill-switch: `is_voice_mode_enabled?/0`
    2. Anthropic auth check: non-OAuth users get a sign-in hint.
    3. Recording availability (microphone) via `ClaudeCode.Services.Voice`.
    4. Voice stream API key availability via `ClaudeCode.Services.Voice`.
    5. OS-level audio recording tools (SoX / equivalent).
    6. Microphone permission probe — fires the OS permission dialog early
       so the user sees it now, not on first hold-to-talk activation.

  When all checks pass the setting is persisted and a confirmation message
  with the configured push-to-talk keybinding is returned.

  ## Language hint

  The dictation language (resolved from `language` in settings) is shown
  up to `@lang_hint_max_shows` times after a new enable, or whenever
  the resolved STT language changes. The show-count is persisted in global
  config so it survives process restarts.
  """

  require Logger

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Services.Voice
  alias ClaudeCode.Utils.Config

  @lang_hint_max_shows 2

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Toggle voice mode.

  Returns `{:ok, message}` — the message should be displayed to the user.
  """
  @spec call() :: {:ok, String.t()}
  def call do
    cond do
      not is_voice_mode_enabled?() ->
        if not is_anthropic_auth_enabled?() do
          {:ok, "Voice mode requires a Claude.ai account. Please run /login to sign in."}
        else
          {:ok, "Voice mode is not available."}
        end

      currently_enabled?() ->
        disable_voice()

      true ->
        enable_voice()
    end
  end

  # ── Private: disable path ───────────────────────────────────────────────────

  defp disable_voice do
    case Config.update_settings("userSettings", %{voice_enabled: false}) do
      {:error, _} ->
        {:ok, "Failed to update settings. Check your settings file for syntax errors."}

      :ok ->
        notify_settings_change("userSettings")
        Analytics.log_event("tengu_voice_toggled", %{enabled: false})
        {:ok, "Voice mode disabled."}
    end
  end

  # ── Private: enable path ────────────────────────────────────────────────────

  defp enable_voice do
    with :ok <- check_recording_availability(),
         :ok <- check_voice_stream_available(),
         :ok <- check_voice_dependencies(),
         :ok <- request_microphone_permission() do
      persist_voice_enabled()
    end
  end

  defp check_recording_availability do
    case Voice.check_recording_availability() do
      {:ok, :available} ->
        :ok

      {:error, reason} ->
        {:ok, reason || "Voice mode is not available in this environment."}
    end
  end

  defp check_voice_stream_available do
    if Voice.voice_stream_available?() do
      :ok
    else
      {:ok, "Voice mode requires a Claude.ai account. Please run /login to sign in."}
    end
  end

  defp check_voice_dependencies do
    case Voice.check_voice_dependencies() do
      {:ok, :available} ->
        :ok

      {:error, %{install_command: cmd}} when is_binary(cmd) ->
        {:ok, "No audio recording tool found.\nInstall audio recording tools? Run: #{cmd}"}

      {:error, _} ->
        {:ok, "No audio recording tool found.\nInstall SoX manually for audio recording."}
    end
  end

  defp request_microphone_permission do
    if Voice.request_microphone_permission() do
      :ok
    else
      guidance = mic_guidance()
      {:ok, "Microphone access is denied. To enable it, go to #{guidance}, then run /voice again."}
    end
  end

  defp persist_voice_enabled do
    case Config.update_settings("userSettings", %{voice_enabled: true}) do
      {:error, _} ->
        {:ok, "Failed to update settings. Check your settings file for syntax errors."}

      :ok ->
        notify_settings_change("userSettings")
        Analytics.log_event("tengu_voice_toggled", %{enabled: true})
        build_success_message()
    end
  end

  defp build_success_message do
    key = get_push_to_talk_key()
    settings = Config.get_initial_settings()
    stt = Voice.normalize_language_for_stt(settings[:language])
    cfg = Config.get_global()

    lang_changed = cfg[:voice_lang_hint_last_language] != stt.code
    prior_count = if lang_changed, do: 0, else: cfg[:voice_lang_hint_shown_count] || 0
    show_hint = not stt.fell_back_from and prior_count < @lang_hint_max_shows

    lang_note =
      cond do
        stt.fell_back_from ->
          " Note: \"#{stt.fell_back_from}\" is not a supported dictation language;" <>
            " using English. Change it via /config."

        show_hint ->
          " Dictation language: #{stt.code} (/config to change)."

        true ->
          ""
      end

    if lang_changed or show_hint do
      Config.save_global(fn prev ->
        prev
        |> Map.put(:voice_lang_hint_shown_count, prior_count + if(show_hint, do: 1, else: 0))
        |> Map.put(:voice_lang_hint_last_language, stt.code)
      end)
    end

    {:ok, "Voice mode enabled. Hold #{key} to record.#{lang_note}"}
  end

  # ── Private: helpers ─────────────────────────────────────────────────────────

  defp is_voice_mode_enabled? do
    case Application.get_env(:claude_code, :is_voice_mode_enabled_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  defp is_anthropic_auth_enabled? do
    case Application.get_env(:claude_code, :is_anthropic_auth_enabled_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  defp currently_enabled? do
    settings = Config.get_initial_settings()
    settings[:voice_enabled] == true
  end

  defp notify_settings_change(source) do
    case Application.get_env(:claude_code, :settings_change_notify_fn) do
      f when is_function(f, 1) -> f.(source)
      _ -> :ok
    end
  end

  defp get_push_to_talk_key do
    case Application.get_env(:claude_code, :get_shortcut_display_fn) do
      f when is_function(f, 3) -> f.("voice:pushToTalk", "Chat", "Space")
      _ -> "Space"
    end
  end

  defp mic_guidance do
    case :os.type() do
      {:win32, _} -> "Settings \u2192 Privacy \u2192 Microphone"
      {:unix, :linux} -> "your system's audio settings"
      _ -> "System Settings \u2192 Privacy & Security \u2192 Microphone"
    end
  end
end
