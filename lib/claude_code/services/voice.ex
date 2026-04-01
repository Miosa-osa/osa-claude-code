defmodule ClaudeCode.Services.Voice do
  @moduledoc """
  Voice input service.

  Handles audio recording for push-to-talk voice input. The recording
  backend is selected via a fallback chain:

  1. **Native audio module** (`audio_capture_napi`) — in-process mic access
     via cpal (CoreAudio on macOS, ALSA on Linux, WASAPI on Windows).
  2. **arecord** — ALSA-based recording on Linux. Probed before use:
     `arecord` can be installed but still fail to open a device (WSL1,
     Win10-WSL2, headless Linux without PulseAudio).
  3. **SoX `rec`** — fallback for macOS and Linux. Supports built-in
     silence detection via the `silence` effect.

  ## Platform notes

  - Windows: native module required; no supported fallback.
  - WSL1 / headless Linux without ALSA: no audio device available.
  - WSL2 + WSLg (Win11): PulseAudio via RDP works; arecord succeeds.

  ## Recording format

  All backends record raw PCM: 16 kHz, 16-bit signed, mono.

  ## Dependency check

  `check_voice_dependencies/0` and `check_recording_availability/0` verify
  that the chosen backend is actually operational before the user presses
  the voice key, avoiding late failures during a recording.

  Ported from: src/services/voice.ts
  """

  require Logger

  # ── Constants ─────────────────────────────────────────────────────────────

  @recording_sample_rate 16_000
  @recording_channels 1
  # SoX silence detection thresholds
  @silence_duration_secs "2.0"
  @silence_threshold "3%"

  # ── Types ─────────────────────────────────────────────────────────────────

  @type recording_availability :: %{
          required(:available) => boolean(),
          required(:reason) => String.t() | nil
        }

  @type voice_dependencies :: %{
          required(:available) => boolean(),
          required(:missing) => [String.t()],
          required(:install_command) => String.t() | nil
        }

  @type recording_options :: %{optional(:silence_detection) => boolean()}

  # ── Module state ──────────────────────────────────────────────────────────

  # We use the process dictionary on the caller's process to track active
  # recordings, mirroring the module-level mutable state in the TypeScript source.
  # For production use, a GenServer would manage this state per session.

  defp active_recorder_key, do: :voice_active_recorder
  defp native_recording_active_key, do: :voice_native_recording_active

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Check whether all dependencies are available for voice recording.

  Returns a `t:voice_dependencies/0` map with `available: true` when at least
  one backend can record, and the install command if the primary one is missing.
  """
  @spec check_voice_dependencies() :: voice_dependencies()
  def check_voice_dependencies do
    if native_audio_available?() do
      %{available: true, missing: [], install_command: nil}
    else
      case :os.type() do
        {:win32, _} ->
          %{
            available: false,
            missing: ["Voice mode requires the native audio module (not loaded)"],
            install_command: nil
          }

        _ ->
          if linux?() and has_command?("arecord") do
            %{available: true, missing: [], install_command: nil}
          else
            check_sox_dependencies()
          end
      end
    end
  end

  @doc """
  Check whether the recording backend can actually open an audio device.

  Unlike `check_voice_dependencies/0`, this performs a live probe of the
  arecord backend (if selected) to verify the device is accessible.
  """
  @spec check_recording_availability() :: recording_availability()
  def check_recording_availability do
    if running_on_homespace?() or running_remote?() do
      %{
        available: false,
        reason:
          "Voice mode requires microphone access, but no audio device is available in this environment.\n\nTo use voice mode, run Claude Code locally instead."
      }
    else
      if native_audio_available?() do
        %{available: true, reason: nil}
      else
        check_fallback_availability()
      end
    end
  end

  @doc """
  Request microphone permission on platforms that require it (macOS).

  Starts and immediately stops a recording to trigger the system permission
  dialog. Returns `true` if permission was granted or not required.
  """
  @spec request_microphone_permission() :: boolean()
  def request_microphone_permission do
    unless native_audio_available?() do
      # Non-native platforms skip this check
      true
    else
      case start_recording(fn _chunk -> :ok end, fn -> :ok end, %{silence_detection: false}) do
        true ->
          stop_recording()
          true

        false ->
          false
      end
    end
  end

  @doc """
  Start recording audio.

  - `on_data` is called with each raw PCM chunk (`binary()`)
  - `on_end` is called when recording stops (silence detected or `stop_recording/0` called)
  - `opts` supports `silence_detection: false` to disable auto-stop on silence

  Returns `true` on success, `false` if no backend is available.
  """
  @spec start_recording(
          on_data :: (binary() -> any()),
          on_end :: (-> any()),
          opts :: recording_options()
        ) :: boolean()
  def start_recording(on_data, on_end, opts \\ %{}) do
    use_silence_detection = Map.get(opts, :silence_detection, true)

    Logger.debug("[Voice] startRecording called, platform=#{platform()}")

    if native_audio_available?() and linux_has_alsa_cards?() do
      start_native_recording(on_data, on_end, use_silence_detection)
    else
      case :os.type() do
        {:win32, _} ->
          Logger.debug("[Voice] Windows native recording unavailable, no fallback")
          false

        _ ->
          if linux?() and has_command?("arecord") and probe_arecord_ok?() do
            start_arecord_recording(on_data, on_end)
          else
            start_sox_recording(on_data, on_end, use_silence_detection)
          end
      end
    end
  end

  @doc """
  Stop the active recording.

  Terminates the native module recording or sends SIGTERM to the active
  subprocess. Safe to call when no recording is active.
  """
  @spec stop_recording() :: :ok
  def stop_recording do
    cond do
      Process.get(native_recording_active_key()) ->
        stop_native_audio()
        Process.put(native_recording_active_key(), false)
        :ok

      port = Process.get(active_recorder_key()) ->
        Port.close(port)
        Process.delete(active_recorder_key())
        :ok

      pid = Process.get(:voice_active_pid) ->
        System.cmd("kill", ["-TERM", to_string(pid)])
        Process.delete(:voice_active_pid)
        :ok

      true ->
        :ok
    end
  end

  # ── Private — native audio ─────────────────────────────────────────────────

  defp start_native_recording(on_data, on_end, use_silence_detection) do
    native_fn = Application.get_env(:claude_code, :native_audio_start_fn)

    if is_function(native_fn, 3) do
      case native_fn.(on_data, on_end, use_silence_detection) do
        true ->
          Process.put(native_recording_active_key(), true)
          true

        _ ->
          # Native failed, fall through to fallback
          if linux?() and has_command?("arecord") and probe_arecord_ok?() do
            start_arecord_recording(on_data, on_end)
          else
            start_sox_recording(on_data, on_end, use_silence_detection)
          end
      end
    else
      # No native module configured, try fallbacks
      start_sox_recording(on_data, on_end, use_silence_detection)
    end
  end

  defp stop_native_audio do
    stop_fn = Application.get_env(:claude_code, :native_audio_stop_fn)
    if is_function(stop_fn, 0), do: stop_fn.()
    :ok
  end

  defp native_audio_available? do
    case Application.get_env(:claude_code, :native_audio_available_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  # ── Private — arecord ─────────────────────────────────────────────────────

  defp start_arecord_recording(on_data, on_end) do
    args = [
      "-f", "S16_LE",
      "-r", to_string(@recording_sample_rate),
      "-c", to_string(@recording_channels),
      "-t", "raw",
      "-q",
      "-"
    ]

    spawn_recorder("arecord", args, on_data, on_end)
  end

  defp probe_arecord_ok? do
    # Memoized per process
    case Process.get(:voice_arecord_probe) do
      nil ->
        result = do_probe_arecord()
        Process.put(:voice_arecord_probe, result)
        result

      cached ->
        cached
    end
  end

  defp do_probe_arecord do
    try do
      args = [
        "-f", "S16_LE",
        "-r", to_string(@recording_sample_rate),
        "-c", to_string(@recording_channels),
        "-t", "raw",
        "/dev/null"
      ]

      # Spawn arecord, wait 150ms — if still alive, the device opened successfully
      port =
        Port.open({:spawn_executable, System.find_executable("arecord") || "arecord"},
          args: args,
          stderr_to_stdout: false
        )

      :timer.sleep(150)

      case Port.info(port) do
        nil ->
          # Process exited before 150ms — device open failed
          false

        _ ->
          # Still running — device opened ok
          Port.close(port)
          true
      end
    rescue
      _ -> false
    end
  end

  # ── Private — SoX ─────────────────────────────────────────────────────────

  defp start_sox_recording(on_data, on_end, use_silence_detection) do
    args =
      [
        "-q",
        "--buffer", "1024",
        "-t", "raw",
        "-r", to_string(@recording_sample_rate),
        "-e", "signed",
        "-b", "16",
        "-c", to_string(@recording_channels),
        "-"
      ] ++
        if use_silence_detection do
          [
            "silence",
            "1", "0.1", @silence_threshold,
            "1", @silence_duration_secs, @silence_threshold
          ]
        else
          []
        end

    spawn_recorder("rec", args, on_data, on_end)
  end

  # ── Private — generic subprocess recorder ─────────────────────────────────

  defp spawn_recorder(executable, args, on_data, on_end) do
    exe = System.find_executable(executable)

    unless exe do
      Logger.warning("[Voice] #{executable} not found in PATH")
      false
    else
      try do
        pid =
          spawn_link(fn ->
            port =
              Port.open({:spawn_executable, exe},
                args: args,
                binary: true,
                packet: 0
              )

            Process.put(active_recorder_key(), port)
            recorder_loop(port, on_data, on_end)
          end)

        Process.put(:voice_active_pid, pid)
        true
      rescue
        e ->
          Logger.error("[Voice] Failed to spawn #{executable}: #{Exception.message(e)}")
          on_end.()
          false
      end
    end
  end

  defp recorder_loop(port, on_data, on_end) do
    receive do
      {^port, {:data, chunk}} ->
        on_data.(chunk)
        recorder_loop(port, on_data, on_end)

      {^port, :closed} ->
        on_end.()

      {:EXIT, ^port, _reason} ->
        on_end.()
    end
  end

  # ── Private — dependency checks ───────────────────────────────────────────

  defp check_sox_dependencies do
    if has_command?("rec") do
      %{available: true, missing: [], install_command: nil}
    else
      pm = detect_package_manager()

      %{
        available: false,
        missing: ["sox (rec command)"],
        install_command: pm
      }
    end
  end

  defp check_fallback_availability do
    wsl_no_audio_reason =
      "Voice mode could not access an audio device in WSL.\n\nWSL2 with WSLg (Windows 11) provides audio via PulseAudio — if you are on Windows 10 or WSL1, run Claude Code in native Windows instead."

    case :os.type() do
      {:win32, _} ->
        %{
          available: false,
          reason: "Voice recording requires the native audio module, which could not be loaded."
        }

      {:unix, _} ->
        if linux?() do
          if has_command?("arecord") do
            if probe_arecord_ok?() do
              %{available: true, reason: nil}
            else
              if wsl?() do
                %{available: false, reason: wsl_no_audio_reason}
              else
                # Try SoX fallback
                check_sox_availability(wsl_no_audio_reason)
              end
            end
          else
            check_sox_availability(wsl_no_audio_reason)
          end
        else
          check_sox_availability(wsl_no_audio_reason)
        end

      _ ->
        check_sox_availability(wsl_no_audio_reason)
    end
  end

  defp check_sox_availability(wsl_no_audio_reason) do
    if has_command?("rec") do
      %{available: true, reason: nil}
    else
      if wsl?() do
        %{available: false, reason: wsl_no_audio_reason}
      else
        pm = detect_package_manager()

        reason =
          if pm do
            "Voice mode requires SoX for audio recording. Install it with: #{pm}"
          else
            "Voice mode requires SoX for audio recording. Install SoX manually:\n  macOS: brew install sox\n  Ubuntu/Debian: sudo apt-get install sox\n  Fedora: sudo dnf install sox"
          end

        %{available: false, reason: reason}
      end
    end
  end

  defp has_command?(cmd) do
    case System.cmd(cmd, ["--version"], stderr_to_stdout: true) do
      {_, _} -> true
    end
  rescue
    _ -> false
  end

  defp detect_package_manager do
    case :os.type() do
      {:unix, :darwin} ->
        if has_command?("brew"), do: "brew install sox", else: nil

      {:unix, _} ->
        cond do
          has_command?("apt-get") -> "sudo apt-get install sox"
          has_command?("dnf") -> "sudo dnf install sox"
          has_command?("pacman") -> "sudo pacman -S sox"
          true -> nil
        end

      _ ->
        nil
    end
  end

  defp linux? do
    match?({:unix, :linux}, :os.type())
  end

  defp linux_has_alsa_cards? do
    case File.read("/proc/asound/cards") do
      {:ok, content} ->
        trimmed = String.trim(content)
        trimmed != "" and not String.contains?(trimmed, "no soundcards")

      _ ->
        false
    end
  end

  defp platform do
    case :os.type() do
      {:win32, _} -> "win32"
      {:unix, :darwin} -> "darwin"
      {:unix, :linux} -> "linux"
      other -> inspect(other)
    end
  end

  defp wsl? do
    case File.read("/proc/version") do
      {:ok, content} -> String.contains?(String.downcase(content), "microsoft")
      _ -> false
    end
  end

  defp running_on_homespace? do
    System.get_env("HOMESPACE") in ["1", "true"]
  end

  defp running_remote? do
    System.get_env("CLAUDE_CODE_REMOTE") in ["1", "true"]
  end
end
