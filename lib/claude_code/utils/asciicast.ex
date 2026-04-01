defmodule ClaudeCode.Utils.Asciicast do
  @moduledoc """
  Terminal recording in asciicast v2 format.

  Ported from: src/utils/asciicast.ts

  ## Format

  An asciicast v2 file is line-delimited JSON:

      {"version":2,"width":220,"height":50,"timestamp":1711929600,...}
      [0.0, "o", "output text"]
      [1.2, "o", "more output"]
      [2.0, "r", "200x50"]      ← resize event

  Each event line is a three-element JSON array: `[elapsed_seconds, type, data]`.
  Type `"o"` is stdout output; type `"r"` is a resize event.

  ## Activation

  Recording is enabled only when both conditions are met:
    1. `CLAUDE_CODE_TERMINAL_RECORDING=1`
    2. `USER_TYPE=ant` (internal users only)

  Set `CLAUDE_RECORDING_PATH` to override the default path.

  ## File Naming

  Each session launch produces a file:

      ~/.claude/projects/<sanitized_cwd>/<session_id>-<start_ts_ms>.cast

  On `--resume` the file is renamed to use the resumed session ID.

  ## Playback

  Use `asciinema play <file>` to replay a recording.
  """

  require Logger

  @event_type_output "o"
  @event_type_resize "r"
  @default_cols 220
  @default_rows 50
  # Write to disk at most every 500ms
  @flush_interval_ms 500
  # Flush after 50 buffered events
  @max_buffer_size 50

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type header :: %{
          version: 2,
          width: non_neg_integer(),
          height: non_neg_integer(),
          timestamp: non_neg_integer(),
          env: %{String.t() => String.t()}
        }

  @type event :: {float(), String.t(), String.t()}

  @type recorder_state :: %{
          file_path: String.t(),
          start_time_ms: non_neg_integer(),
          session_id: String.t(),
          cwd: String.t(),
          cols: non_neg_integer(),
          rows: non_neg_integer(),
          buffer: [String.t()],
          last_flush_ms: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Path management
  # ---------------------------------------------------------------------------

  @doc """
  Return the recording file path for `session_id` and `cwd`.

  Returns `nil` when recording is disabled (wrong user type or env not set).
  The `start_ts_ms` parameter is used to generate a unique filename per launch.
  """
  @spec get_record_file_path(String.t(), String.t(), non_neg_integer()) :: String.t() | nil
  def get_record_file_path(session_id, cwd, start_ts_ms \\ 0) do
    if recording_enabled?() do
      path =
        System.get_env("CLAUDE_RECORDING_PATH") ||
          build_default_path(session_id, cwd, start_ts_ms)

      path
    else
      nil
    end
  end

  @doc """
  Return all `.cast` files associated with `session_id` in `cwd`.

  Files are returned sorted by filename (chronological by timestamp suffix).
  """
  @spec get_session_recording_paths(String.t(), String.t()) :: [String.t()]
  def get_session_recording_paths(session_id, cwd) do
    project_dir = project_dir_for_cwd(cwd)

    case File.ls(project_dir) do
      {:error, _} ->
        []

      {:ok, files} ->
        files
        |> Enum.filter(fn f ->
          String.starts_with?(f, session_id) and String.ends_with?(f, ".cast")
        end)
        |> Enum.sort()
        |> Enum.map(&Path.join(project_dir, &1))
    end
  end

  # ---------------------------------------------------------------------------
  # Recording lifecycle
  # ---------------------------------------------------------------------------

  @doc """
  Create a new recorder state and write the asciicast header to disk.

  Returns `{:ok, state}` on success or `{:error, reason}` on failure.
  """
  @spec start_recording(String.t(), String.t(), keyword()) ::
          {:ok, recorder_state()} | {:error, term()}
  def start_recording(session_id, cwd, opts \\ []) do
    start_ts_ms = System.monotonic_time(:millisecond)

    case get_record_file_path(session_id, cwd, start_ts_ms) do
      nil ->
        {:error, :recording_disabled}

      file_path ->
        cols = Keyword.get(opts, :cols, terminal_cols())
        rows = Keyword.get(opts, :rows, terminal_rows())

        header = %{
          version: 2,
          width: cols,
          height: rows,
          timestamp: div(System.system_time(:millisecond), 1000),
          env: %{
            "SHELL" => System.get_env("SHELL") || "",
            "TERM" => System.get_env("TERM") || ""
          }
        }

        with :ok <- File.mkdir_p(Path.dirname(file_path)),
             :ok <- write_header(file_path, header) do
          state = %{
            file_path: file_path,
            start_time_ms: start_ts_ms,
            session_id: session_id,
            cwd: cwd,
            cols: cols,
            rows: rows,
            buffer: [],
            last_flush_ms: start_ts_ms
          }

          {:ok, state}
        end
    end
  end

  @doc """
  Record a stdout output event.

  Returns updated recorder state (possibly after flushing the buffer).
  """
  @spec record_output(recorder_state(), String.t()) :: recorder_state()
  def record_output(%{start_time_ms: start_ms} = state, text) when is_binary(text) do
    elapsed = (System.monotonic_time(:millisecond) - start_ms) / 1000.0
    event_line = encode_event({elapsed, @event_type_output, text})
    maybe_flush(%{state | buffer: [event_line | state.buffer]})
  end

  @doc """
  Record a terminal resize event.
  """
  @spec record_resize(recorder_state(), non_neg_integer(), non_neg_integer()) ::
          recorder_state()
  def record_resize(%{start_time_ms: start_ms} = state, cols, rows) do
    elapsed = (System.monotonic_time(:millisecond) - start_ms) / 1000.0
    event_line = encode_event({elapsed, @event_type_resize, "#{cols}x#{rows}"})
    maybe_flush(%{state | buffer: [event_line | state.buffer], cols: cols, rows: rows})
  end

  @doc """
  Flush any buffered events to disk immediately.

  Returns updated state with empty buffer.
  """
  @spec flush(recorder_state()) :: {:ok, recorder_state()} | {:error, term()}
  def flush(%{buffer: []} = state), do: {:ok, state}

  def flush(state) do
    lines = state.buffer |> Enum.reverse() |> Enum.join()

    case File.write(state.file_path, lines, [:append]) do
      :ok ->
        {:ok,
         %{
           state
           | buffer: [],
             last_flush_ms: System.monotonic_time(:millisecond)
         }}

      {:error, reason} ->
        Logger.warning("[Asciicast] Failed to flush recording: #{inspect(reason)}")
        {:ok, %{state | buffer: []}}
    end
  end

  @doc """
  Finish recording: flush remaining buffer and return the file path.
  """
  @spec stop_recording(recorder_state()) ::
          {:ok, String.t()} | {:error, term()}
  def stop_recording(state) do
    case flush(state) do
      {:ok, _} -> {:ok, state.file_path}
      error -> error
    end
  end

  @doc """
  Rename the recording file to use a new session ID.

  Used when `--resume` changes the active session ID after recording started.
  """
  @spec rename_for_session(recorder_state(), String.t()) ::
          {:ok, recorder_state()} | {:error, term()}
  def rename_for_session(state, new_session_id) do
    project_dir = project_dir_for_cwd(state.cwd)
    ts_part = Path.basename(state.file_path) |> extract_timestamp_suffix()

    new_filename = "#{new_session_id}-#{ts_part}.cast"
    new_path = Path.join(project_dir, new_filename)

    case File.rename(state.file_path, new_path) do
      :ok ->
        Logger.debug("[Asciicast] Renamed recording to #{new_filename}")
        {:ok, %{state | file_path: new_path, session_id: new_session_id}}

      {:error, reason} ->
        Logger.warning("[Asciicast] Failed to rename recording: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Playback helpers
  # ---------------------------------------------------------------------------

  @doc """
  Parse an asciicast v2 file and return a list of events.

  Returns `{:ok, {header, events}}` or `{:error, reason}`.
  """
  @spec parse_recording(String.t()) ::
          {:ok, {header(), [event()]}} | {:error, term()}
  def parse_recording(file_path) do
    case File.read(file_path) do
      {:error, reason} ->
        {:error, reason}

      {:ok, content} ->
        lines = String.split(content, "\n", trim: true)

        case lines do
          [] ->
            {:error, :empty_file}

          [header_line | event_lines] ->
            case Jason.decode(header_line) do
              {:error, _} ->
                {:error, :invalid_header}

              {:ok, raw_header} ->
                header = parse_header(raw_header)

                events =
                  event_lines
                  |> Enum.map(&Jason.decode/1)
                  |> Enum.flat_map(fn
                    {:ok, [elapsed, type, data]} -> [{elapsed, type, data}]
                    _ -> []
                  end)

                {:ok, {header, events}}
            end
        end
    end
  end

  @doc """
  Return the total duration (in seconds) of a recording from its event list.
  """
  @spec recording_duration([event()]) :: float()
  def recording_duration([]), do: 0.0

  def recording_duration(events) do
    {elapsed, _, _} = List.last(events)
    elapsed
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec recording_enabled?() :: boolean()
  defp recording_enabled? do
    System.get_env("USER_TYPE") == "ant" and
      env_truthy?("CLAUDE_CODE_TERMINAL_RECORDING")
  end

  @spec build_default_path(String.t(), String.t(), non_neg_integer()) :: String.t()
  defp build_default_path(session_id, cwd, start_ts_ms) do
    ts = if start_ts_ms == 0, do: System.system_time(:millisecond), else: start_ts_ms
    filename = "#{session_id}-#{ts}.cast"
    Path.join(project_dir_for_cwd(cwd), filename)
  end

  @spec project_dir_for_cwd(String.t()) :: String.t()
  defp project_dir_for_cwd(cwd) do
    config_home =
      System.get_env("CLAUDE_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".claude")

    sanitized = cwd |> String.replace("/", "-") |> String.trim_leading("-")
    Path.join([config_home, "projects", sanitized])
  end

  @spec write_header(String.t(), header()) :: :ok | {:error, term()}
  defp write_header(file_path, header) do
    case Jason.encode(header) do
      {:ok, json} ->
        File.write(file_path, json <> "\n", [:write])

      {:error, reason} ->
        {:error, {:json_encode, reason}}
    end
  end

  @spec encode_event(event()) :: String.t()
  defp encode_event({elapsed, type, data}) do
    Jason.encode!([elapsed, type, data]) <> "\n"
  end

  @spec maybe_flush(recorder_state()) :: recorder_state()
  defp maybe_flush(state) do
    now = System.monotonic_time(:millisecond)
    buffer_size = length(state.buffer)
    time_since_flush = now - state.last_flush_ms

    if buffer_size >= @max_buffer_size or time_since_flush >= @flush_interval_ms do
      {:ok, flushed} = flush(state)
      flushed
    else
      state
    end
  end

  @spec extract_timestamp_suffix(String.t()) :: String.t()
  defp extract_timestamp_suffix(filename) do
    # filename format: <session_id>-<ts>.cast
    # Extract the timestamp part
    base = Path.rootname(filename)

    case String.split(base, "-") |> List.last() do
      nil -> to_string(System.system_time(:millisecond))
      ts -> ts
    end
  end

  @spec parse_header(map()) :: header()
  defp parse_header(raw) do
    %{
      version: Map.get(raw, "version", 2),
      width: Map.get(raw, "width", @default_cols),
      height: Map.get(raw, "height", @default_rows),
      timestamp: Map.get(raw, "timestamp", 0),
      env: Map.get(raw, "env", %{})
    }
  end

  @spec terminal_cols() :: non_neg_integer()
  defp terminal_cols do
    case :io.columns() do
      {:ok, cols} -> cols
      _ -> @default_cols
    end
  end

  @spec terminal_rows() :: non_neg_integer()
  defp terminal_rows do
    case :io.rows() do
      {:ok, rows} -> rows
      _ -> @default_rows
    end
  end

  @spec env_truthy?(String.t()) :: boolean()
  defp env_truthy?(key) do
    System.get_env(key) in ["1", "true", "yes", "on"]
  end
end
