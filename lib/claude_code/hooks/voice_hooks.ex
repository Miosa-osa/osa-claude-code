defmodule ClaudeCode.Hooks.VoiceHooks do
  @moduledoc """
  Voice input and STT integration hooks.

  Ports the following TypeScript hooks:
  - useVoice.ts — hold-to-talk voice recording and STT transcription
  - useVoiceIntegration.tsx — integrates voice with the REPL input flow
  - useVoiceEnabled.ts — see ModelHooks.voice_enabled?/1 (shared with model config)

  Note: useVoiceEnabled is handled in `ClaudeCode.Hooks.ModelHooks` since it
  also reads from model/settings state.

  In Elixir:
  - Voice recording uses a Port wrapping the native audio module (macOS) or SoX
  - STT transcription is handled by `ClaudeCode.Services.Voice.StreamStt`
  - Voice state (:idle | :recording | :transcribing | :error) is managed
    as a field in AppState
  - PubSub broadcasts `{:voice_state_changed, state}` on transitions
  - Key hold detection uses `Process.send_after` with auto-repeat timeout

  Architecture note:
  The TS hook used auto-repeat key events to detect hold-to-release timing.
  In Elixir we use a timer: if no `:voice_key_held` message arrives within
  `@release_timeout_ms`, recording stops automatically.
  """

  require Logger

  @pubsub ClaudeCode.PubSub

  @release_timeout_ms 300

  # ---------------------------------------------------------------------------
  # Voice state types
  # ---------------------------------------------------------------------------

  @type voice_mode :: :idle | :recording | :transcribing | :error

  @type voice_state :: %{
          mode: voice_mode(),
          transcript: String.t() | nil,
          error: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # useVoice — core voice recording logic
  # ---------------------------------------------------------------------------

  @doc """
  Returns the initial voice state.

  Replaces: initial state in useVoice.ts
  """
  @spec initial_voice_state() :: voice_state()
  def initial_voice_state do
    %{mode: :idle, transcript: nil, error: nil}
  end

  @doc """
  Starts voice recording for the session.
  Launches the audio recording port and transitions to :recording mode.

  Returns `{:ok, new_state, recording_ref}` or `{:error, reason}`.

  Replaces: start recording path in useVoice.ts
  """
  @spec start_recording(
          session_id :: String.t(),
          state :: voice_state()
        ) :: {:ok, voice_state(), reference()} | {:error, term()}
  def start_recording(session_id, %{mode: :idle} = state) do
    case ClaudeCode.Services.Voice.Recorder.start() do
      {:ok, recorder_ref} ->
        new_state = %{state | mode: :recording}
        broadcast_voice_state(session_id, new_state)
        {:ok, new_state, recorder_ref}

      {:error, reason} ->
        error_state = %{state | mode: :error, error: "Failed to start recording: #{inspect(reason)}"}
        broadcast_voice_state(session_id, error_state)
        {:error, reason}
    end
  end

  def start_recording(_session_id, state), do: {:ok, state, nil}

  @doc """
  Stops recording and kicks off STT transcription.

  Replaces: stop recording + STT call in useVoice.ts
  """
  @spec stop_recording_and_transcribe(
          session_id :: String.t(),
          state :: voice_state(),
          recorder_ref :: reference(),
          on_transcript :: (String.t() -> :ok)
        ) :: {:ok, voice_state()} | {:error, term()}
  def stop_recording_and_transcribe(session_id, %{mode: :recording} = state, recorder_ref, on_transcript) do
    case ClaudeCode.Services.Voice.Recorder.stop(recorder_ref) do
      {:ok, audio_data} ->
        new_state = %{state | mode: :transcribing}
        broadcast_voice_state(session_id, new_state)

        Task.start(fn ->
          result = ClaudeCode.Services.Voice.StreamStt.transcribe(audio_data)

          final_state =
            case result do
              {:ok, transcript} ->
                on_transcript.(transcript)
                %{mode: :idle, transcript: transcript, error: nil}

              {:error, reason} ->
                %{mode: :error, transcript: nil, error: inspect(reason)}
            end

          broadcast_voice_state(session_id, final_state)
        end)

        {:ok, new_state}

      {:error, reason} ->
        error_state = %{state | mode: :error, error: inspect(reason)}
        broadcast_voice_state(session_id, error_state)
        {:error, reason}
    end
  end

  def stop_recording_and_transcribe(_session_id, state, _ref, _on_transcript),
    do: {:ok, state}

  @doc """
  Schedules a release timeout. If the voice key is not re-pressed within
  `@release_timeout_ms`, recording will stop.

  Replaces: RELEASE_TIMEOUT_MS timer reset in useVoice.ts
  """
  @spec schedule_release_timeout() :: reference()
  def schedule_release_timeout do
    Process.send_after(self(), :voice_release_timeout, @release_timeout_ms)
  end

  @doc """
  Resets the release timer (called on key auto-repeat events).

  Replaces: timer reset on keydown auto-repeat in useVoice.ts
  """
  @spec reset_release_timeout(old_ref :: reference() | nil) :: reference()
  def reset_release_timeout(old_ref) do
    if old_ref, do: Process.cancel_timer(old_ref)
    schedule_release_timeout()
  end

  # ---------------------------------------------------------------------------
  # useVoiceIntegration — REPL voice integration
  # ---------------------------------------------------------------------------

  @doc """
  Handles a voice keypress event for the session.

  When voice is enabled:
  - Key down (initial or repeat) → start or extend recording
  - No key for `@release_timeout_ms` → stop recording, begin STT

  Returns `{new_state, action}` where action is:
  - `:recording_started` — just started recording
  - `:recording_extended` — hold timer reset
  - `:noop` — voice not enabled or key not matched

  Replaces: handleKeyEvent() from useVoiceIntegration.tsx
  """
  @spec handle_voice_key_event(
          session_id :: String.t(),
          state :: voice_state(),
          voice_enabled :: boolean(),
          release_timer_ref :: reference() | nil,
          on_transcript :: (String.t() -> :ok)
        ) ::
          {voice_state(), reference() | nil, :recording_started | :recording_extended | :noop}
  def handle_voice_key_event(_session_id, state, false, ref, _on_transcript) do
    {state, ref, :noop}
  end

  def handle_voice_key_event(session_id, %{mode: :idle} = state, true, _ref, on_transcript) do
    case start_recording(session_id, state) do
      {:ok, new_state, recorder_ref} ->
        # Store recorder_ref somewhere accessible (e.g. process dictionary for simplicity)
        Process.put(:voice_recorder_ref, recorder_ref)
        Process.put(:voice_on_transcript, on_transcript)
        release_ref = schedule_release_timeout()
        {new_state, release_ref, :recording_started}

      {:error, _} ->
        {state, nil, :noop}
    end
  end

  def handle_voice_key_event(_session_id, %{mode: :recording} = state, true, ref, _on_transcript) do
    # Still holding — reset the release timer
    new_ref = reset_release_timeout(ref)
    {state, new_ref, :recording_extended}
  end

  def handle_voice_key_event(_session_id, state, true, ref, _on_transcript) do
    {state, ref, :noop}
  end

  @doc """
  Handles the release timeout firing. Stops recording and starts transcription.

  Replaces: timeout handler in useVoice.ts
  """
  @spec handle_voice_release_timeout(session_id :: String.t(), state :: voice_state()) ::
          {:ok, voice_state()} | {:error, term()}
  def handle_voice_release_timeout(session_id, state) do
    recorder_ref = Process.get(:voice_recorder_ref)
    on_transcript = Process.get(:voice_on_transcript, fn _t -> :ok end)

    stop_recording_and_transcribe(session_id, state, recorder_ref, on_transcript)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp broadcast_voice_state(session_id, state) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      "session:#{session_id}:voice",
      {:voice_state_changed, state}
    )
  end
end
