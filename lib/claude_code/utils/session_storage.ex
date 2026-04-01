defmodule ClaudeCode.Utils.SessionStorage do
  @moduledoc """
  Session persistence — JSONL files on disk, one per session.

  Ported from: src/utils/sessionStorage.ts (5 105 LOC)

  Storage layout (mirrors the TypeScript source)
  -----------------------------------------------
    ~/.claude/projects/<sanitized_cwd>/<session_id>.jsonl

  Each line in the JSONL file is one `Entry` JSON object. The set of entry
  types that matter for this Elixir port:
    - TranscriptMessage: `user`, `assistant`, `attachment`, `system` messages
    - `custom-title`   : user-set session title
    - `ai-title`       : AI-generated title
    - `last-prompt`    : most recent user prompt (for --resume picker)
    - `summary`        : compact summary text

  Lite metadata reads (for the --resume picker) scan only the first and
  last 64 KB of the file so large sessions don't cause unbounded memory use.

  API
  ---
    save_session/1          — persist a session snapshot to disk
    load_session/1          — reload a session (messages + config) from disk
    most_recent_session/1   — return the most recently modified session_id in a cwd
    list_sessions/1         — list all sessions for a cwd, most-recent-first
    list_sessions_lite/2    — list sessions with only filename metadata (fast)
    delete_session/1        — delete a session file
    save_custom_title/2     — append a custom-title entry to a session file
    read_session_metadata/1 — return lite metadata without loading all messages
  """

  require Logger

  # Scan window for lite metadata reads (matches TypeScript LITE_READ_BUF_SIZE)
  @lite_read_buf_size 65_536

  # Maximum file size for full transcript reads (50 MB, matches TS source)
  @max_transcript_read_bytes 50 * 1024 * 1024

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Persist a session to disk as a JSONL transcript file.

  Writes a sequence of `user` / `assistant` entry lines followed by
  metadata entries (`last-prompt`, `custom-title`).

  Returns `:ok` or `{:error, reason}`.
  """
  @spec save_session(map()) :: :ok | {:error, term()}
  def save_session(%{session_id: session_id} = snapshot) do
    cwd = snapshot[:working_directory] || File.cwd!()
    path = transcript_path(session_id, cwd)

    with :ok <- ensure_dir(path),
         :ok <- write_transcript(path, snapshot) do
      :ok
    end
  end

  @doc """
  Load a session from disk by session_id.

  Searches all project directories under the claude config home for a
  matching `<session_id>.jsonl` file. Returns
  `{:ok, %{session_id, config, messages}}` or `{:error, :not_found}`.
  """
  @spec load_session(String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def load_session(session_id) do
    case find_transcript_file(session_id) do
      nil ->
        {:error, :not_found}

      path ->
        read_transcript(path, session_id)
    end
  end

  @doc """
  Return the session_id of the most recently modified session in `cwd`.
  """
  @spec most_recent_session(String.t()) :: {:ok, String.t()} | {:error, :no_sessions}
  def most_recent_session(cwd \\ File.cwd!()) do
    project_dir = project_dir_for(cwd)

    case session_files_with_mtime(project_dir) do
      [] ->
        {:error, :no_sessions}

      files ->
        {path, _mtime} = Enum.max_by(files, fn {_p, mtime} -> mtime end)
        session_id = Path.basename(path, ".jsonl")
        {:ok, session_id}
    end
  end

  @doc """
  List sessions for `cwd` as `SessionMeta` maps, most-recent-first.

  Each map contains:
    session_id, title, first_prompt, created_at, updated_at, model, cwd
  """
  @spec list_sessions(String.t(), keyword()) :: [map()]
  def list_sessions(cwd \\ File.cwd!(), opts \\ []) do
    limit = Keyword.get(opts, :limit)
    project_dir = project_dir_for(cwd)

    files =
      project_dir
      |> session_files_with_mtime()
      |> Enum.sort_by(fn {_p, mtime} -> mtime end, :desc)

    files =
      if limit do
        Enum.take(files, limit)
      else
        files
      end

    files
    |> Task.async_stream(
      fn {path, mtime} ->
        read_lite_metadata(path, mtime)
      end,
      ordered: false,
      timeout: 5_000
    )
    |> Enum.flat_map(fn
      {:ok, meta} when meta != nil -> [meta]
      _ -> []
    end)
    |> Enum.sort_by(& &1.updated_at, {:desc, DateTime})
  end

  @doc """
  Return a list of session file paths + mtime, newest first. No file reads.
  """
  @spec list_sessions_lite(String.t(), keyword()) :: [map()]
  def list_sessions_lite(cwd \\ File.cwd!(), opts \\ []) do
    limit = Keyword.get(opts, :limit)
    project_dir = project_dir_for(cwd)

    files =
      project_dir
      |> session_files_with_mtime()
      |> Enum.sort_by(fn {_p, mtime} -> mtime end, :desc)

    files =
      if limit, do: Enum.take(files, limit), else: files

    Enum.map(files, fn {path, mtime} ->
      %{
        session_id: Path.basename(path, ".jsonl"),
        path: path,
        updated_at: DateTime.from_unix!(mtime, :millisecond)
      }
    end)
  end

  @doc """
  Delete the JSONL transcript for a given session_id.
  """
  @spec delete_session(String.t()) :: :ok | {:error, term()}
  def delete_session(session_id) do
    case find_transcript_file(session_id) do
      nil ->
        {:error, :not_found}

      path ->
        case File.rm(path) do
          :ok -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Append a `custom-title` entry to an existing session file.

  The title written here wins over any AI-generated title when the
  --resume picker reads session metadata.
  """
  @spec save_custom_title(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def save_custom_title(session_id, title, opts \\ []) do
    path = Keyword.get(opts, :full_path) || find_transcript_file(session_id)

    if path do
      entry = %{type: "custom-title", customTitle: title, sessionId: session_id}
      append_entry(path, entry)
    else
      {:error, :not_found}
    end
  end

  @doc """
  Read lite session metadata without deserialising the full transcript.

  Scans the first and last #{@lite_read_buf_size} bytes of the file.
  Returns a metadata map or `nil` on error.
  """
  @spec read_session_metadata(String.t()) :: map() | nil
  def read_session_metadata(path) do
    case File.stat(path) do
      {:ok, %{mtime: mtime, size: size}} ->
        read_lite_metadata(path, mtime, size)

      {:error, _} ->
        nil
    end
  end

  # ── Transcript read/write ──────────────────────────────────────────────

  # Attachment types that MUST be preserved in session files.
  # Without these, resuming a session breaks prompt caching because
  # deferred tool announcements are lost and get re-emitted on resume,
  # shifting the cache prefix and causing massive cache_creation token burn.
  #
  # Fix ported from: https://github.com/Rangizingo/cc-cache-fix
  # Original bug: the TS `db8` function stripped ALL non-hook attachments,
  # including deferred_tools_delta which tracks announced tools.
  @preserved_attachment_types MapSet.new([
    "deferred_tools_delta",
    "mcp_instructions_delta",
    "hook_additional_context"
  ])

  defp write_transcript(path, snapshot) do
    session_id = snapshot.session_id

    lines =
      snapshot.messages
      |> Enum.filter(&should_save_message?/1)
      |> Enum.map(fn msg ->
        entry =
          msg
          |> Map.put(:sessionId, session_id)
          |> Map.put(:version, app_version())
          |> Map.put(:cwd, snapshot[:working_directory] || File.cwd!())

        Jason.encode!(entry) <> "\n"
      end)

    # Metadata entries appended at the end (within the tail scan window)
    metadata_lines = build_metadata_lines(snapshot, session_id)

    content = IO.iodata_to_binary(lines ++ metadata_lines)

    File.write(path, content, [:write])
  rescue
    e -> {:error, e}
  end

  defp build_metadata_lines(snapshot, session_id) do
    lines = []

    lines =
      if snapshot[:title] do
        entry = %{type: "custom-title", customTitle: snapshot.title, sessionId: session_id}
        [Jason.encode!(entry) <> "\n" | lines]
      else
        lines
      end

    # last-prompt: the most recent user text (for picker display)
    last_prompt =
      snapshot.messages
      |> Enum.filter(&(&1[:type] == "user" || &1[:role] == "user"))
      |> Enum.reject(&(&1[:is_meta] == true))
      |> List.last()
      |> extract_user_text()

    lines =
      if last_prompt && last_prompt != "" do
        entry = %{
          type: "last-prompt",
          lastPrompt: String.slice(last_prompt, 0, 200),
          sessionId: session_id
        }

        [Jason.encode!(entry) <> "\n" | lines]
      else
        lines
      end

    Enum.reverse(lines)
  end

  defp extract_user_text(nil), do: nil

  defp extract_user_text(msg) do
    content = get_in(msg, [:message, :content]) || msg[:content] || ""

    case content do
      text when is_binary(text) ->
        text |> String.replace("\n", " ") |> String.trim()

      blocks when is_list(blocks) ->
        blocks
        |> Enum.filter(&(&1[:type] == "text" || &1["type"] == "text"))
        |> Enum.map_join(" ", &(&1[:text] || &1["text"] || ""))
        |> String.replace("\n", " ")
        |> String.trim()

      _ ->
        nil
    end
  end

  defp read_transcript(path, session_id) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > @max_transcript_read_bytes ->
        {:error, {:file_too_large, size}}

      {:ok, _} ->
        do_read_transcript(path, session_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_read_transcript(path, _session_id) do
    case File.read(path) do
      {:ok, content} ->
        {messages, meta} = parse_transcript_lines(content)

        result = %{
          session_id: meta[:session_id] || Path.basename(path, ".jsonl"),
          config: extract_config_from_meta(meta),
          messages: messages,
          title: meta[:title],
          created_at: meta[:created_at],
          working_directory: meta[:cwd]
        }

        {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_transcript_lines(content) do
    lines = String.split(content, "\n", trim: true)

    Enum.reduce(lines, {[], %{}}, fn line, {msgs, meta} ->
      case Jason.decode(line) do
        {:ok, entry} ->
          process_entry(entry, msgs, meta)

        {:error, _} ->
          # Skip malformed lines
          {msgs, meta}
      end
    end)
  end

  # Entry types that become conversation messages
  defp process_entry(%{"type" => t} = entry, msgs, meta)
       when t in ["user", "assistant", "attachment", "system"] do
    msg = atomise_message(entry)
    {msgs ++ [msg], update_meta_from_message(entry, meta)}
  end

  # Metadata-only entries
  defp process_entry(%{"type" => "custom-title", "customTitle" => title} = entry, msgs, meta) do
    sid = entry["sessionId"] || meta[:session_id]
    {msgs, Map.merge(meta, %{title: title, session_id: sid})}
  end

  defp process_entry(%{"type" => "ai-title", "aiTitle" => title} = entry, msgs, meta) do
    sid = entry["sessionId"] || meta[:session_id]
    # Only use AI title if no user-set title exists
    meta = if meta[:title], do: meta, else: Map.merge(meta, %{ai_title: title, session_id: sid})
    {msgs, meta}
  end

  defp process_entry(%{"type" => "last-prompt", "lastPrompt" => lp} = entry, msgs, meta) do
    sid = entry["sessionId"] || meta[:session_id]
    {msgs, Map.merge(meta, %{last_prompt: lp, session_id: sid})}
  end

  defp process_entry(_entry, msgs, meta), do: {msgs, meta}

  defp update_meta_from_message(entry, meta) do
    meta
    |> maybe_update(:session_id, entry["sessionId"])
    |> maybe_update(:cwd, entry["cwd"])
    |> maybe_update(:model, get_in(entry, ["message", "model"]))
    |> (fn m ->
          if !m[:created_at] && entry["timestamp"] do
            case DateTime.from_iso8601(entry["timestamp"]) do
              {:ok, dt, _} -> Map.put(m, :created_at, dt)
              _ -> m
            end
          else
            m
          end
        end).()
  end

  defp maybe_update(map, _key, nil), do: map
  defp maybe_update(map, key, value), do: Map.put_new(map, key, value)

  defp atomise_message(entry) do
    %{
      type: entry["type"],
      role: entry["role"] || entry["type"],
      uuid: entry["uuid"],
      timestamp: entry["timestamp"],
      message: atomise_inner_message(entry["message"]),
      is_meta: entry["isMeta"],
      is_virtual: entry["isVirtual"],
      source_tool_assistant_uuid: entry["sourceToolAssistantUUID"],
      tool_use_result: entry["toolUseResult"]
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp atomise_inner_message(nil), do: nil

  defp atomise_inner_message(msg) when is_map(msg) do
    %{
      role: msg["role"],
      content: normalize_api_content(msg["content"]),
      model: msg["model"],
      id: msg["id"],
      stop_reason: msg["stop_reason"],
      usage: msg["usage"]
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp normalize_api_content(nil), do: []
  defp normalize_api_content(text) when is_binary(text), do: text

  defp normalize_api_content(blocks) when is_list(blocks) do
    Enum.map(blocks, fn block ->
      %{
        type: block["type"],
        text: block["text"],
        id: block["id"],
        name: block["name"],
        input: block["input"],
        tool_use_id: block["tool_use_id"],
        content: block["content"],
        is_error: block["is_error"],
        thinking: block["thinking"]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
    end)
  end

  defp extract_config_from_meta(meta) do
    %{
      model: meta[:model] || "claude-sonnet-4-6",
      working_directory: meta[:cwd] || File.cwd!(),
      permission_mode: :prompt,
      persist_session: true
    }
  end

  # ── Lite metadata read (head + tail scan) ─────────────────────────────

  defp read_lite_metadata(path, mtime_raw, size \\ nil) do
    size =
      size ||
        case File.stat(path) do
          {:ok, s} -> s.size
          _ -> 0
        end

    updated_at =
      case mtime_raw do
        t when is_integer(t) -> DateTime.from_unix!(t)
        {{y, mo, d}, {h, mi, s}} ->
          DateTime.new!(Date.new!(y, mo, d), Time.new!(h, mi, s), "Etc/UTC")
      end

    {head, tail} = read_head_and_tail(path, size)

    session_id = Path.basename(path, ".jsonl")

    first_prompt =
      extract_last_json_string_field(tail, "lastPrompt") ||
        extract_first_prompt_from_chunk(head)

    custom_title =
      extract_last_json_string_field(tail, "customTitle") ||
        extract_last_json_string_field(head, "customTitle") ||
        extract_last_json_string_field(tail, "aiTitle") ||
        extract_last_json_string_field(head, "aiTitle")

    project_path = extract_json_string_field(head, "cwd")
    model = extract_json_string_field(head, "model")
    is_sidechain = String.contains?(head, ~s("isSidechain":true))

    %{
      session_id: session_id,
      path: path,
      title: custom_title,
      first_prompt: first_prompt,
      project_path: project_path,
      model: model,
      is_sidechain: is_sidechain,
      created_at: extract_created_at(head),
      updated_at: updated_at,
      file_size: size
    }
  rescue
    _ -> nil
  end

  # Read the first and last `@lite_read_buf_size` bytes of a file.
  # For files smaller than the buffer, both head and tail are the full content.
  defp read_head_and_tail(path, size) do
    buf = @lite_read_buf_size

    cond do
      size == 0 ->
        {"", ""}

      size <= buf ->
        content = File.read!(path)
        {content, content}

      true ->
        case :file.open(path, [:read, :binary, :raw]) do
          {:ok, fd} ->
            head =
              case :file.pread(fd, 0, buf) do
                {:ok, data} -> data
                _ -> ""
              end

            tail_start = max(0, size - buf)

            tail =
              case :file.pread(fd, tail_start, buf) do
                {:ok, data} -> data
                _ -> ""
              end

            :file.close(fd)
            {head, tail}

          _ ->
            {"", ""}
        end
    end
  end

  # Extract the last value of a JSON string field from a chunk of text.
  # Mirrors `extractLastJsonStringField` in sessionStoragePortable.ts.
  defp extract_last_json_string_field(text, key) when is_binary(text) do
    pattern = ~s("#{key}":")

    case :binary.matches(text, pattern) do
      [] ->
        nil

      matches ->
        {last_pos, _} = List.last(matches)
        value_start = last_pos + byte_size(pattern)
        extract_json_string_value(text, value_start)
    end
  end

  defp extract_last_json_string_field(_, _), do: nil

  # Extract the first value of a JSON string field.
  defp extract_json_string_field(text, key) when is_binary(text) do
    pattern = ~s("#{key}":")

    case :binary.match(text, pattern) do
      :nomatch ->
        nil

      {pos, _} ->
        value_start = pos + byte_size(pattern)
        extract_json_string_value(text, value_start)
    end
  end

  defp extract_json_string_field(_, _), do: nil

  # Read a JSON-encoded string value starting at `offset` in `text`.
  # Handles basic escape sequences; stops at the first unescaped `"`.
  defp extract_json_string_value(text, offset) do
    rest = binary_part(text, offset, max(byte_size(text) - offset, 0))
    # Use iolist accumulation (prepend, reverse at end) to avoid O(n²) binary concatenation
    case do_extract_string(rest, []) do
      [] -> nil
      parts -> IO.iodata_to_binary(Enum.reverse(parts))
    end
  rescue
    _ -> nil
  end

  defp do_extract_string("", []), do: []
  defp do_extract_string("", acc), do: acc

  defp do_extract_string(<<"\"", _rest::binary>>, acc), do: acc

  defp do_extract_string(<<"\\\"", rest::binary>>, acc),
    do: do_extract_string(rest, ["\"" | acc])

  defp do_extract_string(<<"\\n", rest::binary>>, acc),
    do: do_extract_string(rest, ["\n" | acc])

  defp do_extract_string(<<"\\t", rest::binary>>, acc),
    do: do_extract_string(rest, ["\t" | acc])

  defp do_extract_string(<<"\\\\", rest::binary>>, acc),
    do: do_extract_string(rest, ["\\" | acc])

  defp do_extract_string(<<"\\/", rest::binary>>, acc),
    do: do_extract_string(rest, ["/" | acc])

  defp do_extract_string(<<"\\", _::utf8, rest::binary>>, acc),
    do: do_extract_string(rest, acc)

  defp do_extract_string(<<char::utf8, rest::binary>>, acc),
    do: do_extract_string(rest, [<<char::utf8>> | acc])

  # Scan the head chunk for the first meaningful user prompt.
  # Mirrors `extractFirstPromptFromChunk` in sessionStorage.ts.
  defp extract_first_prompt_from_chunk(chunk) when is_binary(chunk) do
    chunk
    |> String.split("\n", trim: true)
    |> Enum.find_value(fn line ->
      if String.contains?(line, ~s("type":"user")) &&
           !String.contains?(line, ~s("tool_result")) &&
           !String.contains?(line, ~s("isMeta":true)) do
        extract_user_prompt_from_line(line)
      end
    end)
  end

  defp extract_first_prompt_from_chunk(_), do: nil

  defp extract_user_prompt_from_line(line) do
    case Jason.decode(line) do
      {:ok, %{"type" => "user", "message" => %{"content" => content}}} ->
        text =
          case content do
            text when is_binary(text) -> text
            blocks when is_list(blocks) ->
              blocks
              |> Enum.filter(&(&1["type"] == "text"))
              |> Enum.map_join(" ", &(&1["text"] || ""))
            _ -> ""
          end

        cleaned = text |> String.replace("\n", " ") |> String.trim()

        if cleaned != "" && !skip_prompt?(cleaned) do
          if String.length(cleaned) > 200 do
            String.slice(cleaned, 0, 197) <> "…"
          else
            cleaned
          end
        end

      _ ->
        nil
    end
  end

  # Skip pattern: matches synthetic markers and XML-like tags at start of line.
  defp skip_prompt?(text) do
    String.match?(text, ~r/^\s*<[a-z][\w-]*[\s>]/) ||
      String.starts_with?(text, "[Request interrupted by user")
  end

  defp extract_created_at(head) do
    case extract_json_string_field(head, "timestamp") do
      nil ->
        nil

      ts ->
        case DateTime.from_iso8601(ts) do
          {:ok, dt, _} -> dt
          _ -> nil
        end
    end
  end

  # ── File system helpers ────────────────────────────────────────────────

  defp transcript_path(session_id, cwd) do
    Path.join(project_dir_for(cwd), "#{session_id}.jsonl")
  end

  defp project_dir_for(cwd) do
    sanitized = sanitize_path(cwd)
    Path.join([claude_config_home(), "projects", sanitized])
  end

  defp claude_config_home do
    System.get_env("CLAUDE_CONFIG_DIR") ||
      Path.join([System.user_home!(), ".claude"])
  end

  # Mirror sanitizePath from TypeScript: replaces non-alphanumeric chars
  # (except `.` and `-`) with `_` to create a safe directory name.
  defp sanitize_path(path) do
    path
    |> String.replace(~r|[^a-zA-Z0-9.\-]|, "_")
    |> String.trim_leading("_")
  end

  defp ensure_dir(file_path) do
    dir = Path.dirname(file_path)

    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mkdir_failed, reason}}
    end
  end

  # Return [{path, mtime_ms}] for all .jsonl files in `dir`.
  defp session_files_with_mtime(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
        |> Enum.flat_map(fn name ->
          path = Path.join(dir, name)

          case File.stat(path, time: :posix) do
            {:ok, %{mtime: mtime}} -> [{path, mtime * 1000}]
            _ -> []
          end
        end)

      {:error, _} ->
        []
    end
  end

  # Filter messages before saving to session file.
  # This is the fix for the db8 bug in the TS codebase where attachment
  # messages (especially deferred_tools_delta) were stripped, breaking
  # prompt caching on session resume.
  defp should_save_message?(%{type: "attachment"} = msg) do
    attachment_type =
      get_in(msg, [:attachment, :type]) ||
        get_in(msg, ["attachment", "type"])

    MapSet.member?(@preserved_attachment_types, attachment_type)
  end

  defp should_save_message?(%{type: "progress"} = _msg), do: false
  defp should_save_message?(_msg), do: true

  # Search every cwd-derived project directory for a file named
  # `<session_id>.jsonl`.
  defp find_transcript_file(session_id) do
    projects_root = Path.join(claude_config_home(), "projects")

    case File.ls(projects_root) do
      {:ok, dirs} ->
        Enum.find_value(dirs, fn dir ->
          path = Path.join([projects_root, dir, "#{session_id}.jsonl"])
          if File.exists?(path), do: path
        end)

      {:error, _} ->
        nil
    end
  end

  defp append_entry(path, entry) do
    line = Jason.encode!(entry) <> "\n"

    case File.write(path, line, [:append]) do
      :ok -> :ok
      {:error, :enoent} ->
        with :ok <- ensure_dir(path),
             :ok <- File.write(path, line, [:append]) do
          :ok
        end
      {:error, reason} -> {:error, reason}
    end
  end

  defp app_version do
    case :application.get_key(:claude_code, :vsn) do
      {:ok, vsn} -> List.to_string(vsn)
      _ -> "0.0.0"
    end
  end
end
