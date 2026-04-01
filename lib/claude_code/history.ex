defmodule ClaudeCode.History do
  @moduledoc """
  Conversation history management.

  Ported from: src/history.ts (464 LOC)

  Responsibilities
  ----------------
    - Load and cache the per-project REPL input history (for up-arrow recall)
    - Provide a searchable session-resume picker
    - Track pending (in-memory, not-yet-flushed) history entries
    - Store prompts as JSONL lines in `~/.claude/history.jsonl`

  JSONL entry shape (mirrors LogEntry in history.ts)
  ---------------------------------------------------
    %{
      display:        "user-visible prompt string",
      pasted_contents: %{id => stored_pasted_content},
      timestamp:      unix_ms integer,
      project:        "/absolute/path/to/project",
      session_id:     "uuid"
    }

  Public API
  ----------
    add_to_history/1        — queue a history entry; flushed async to disk
    remove_last_from_history/0 — undo the most recent add (for ESC rewind)
    get_history/1            — yield entries for current project, session first
    pick_session/1           — interactive session picker for --resume
    search_history/2         — search history entries by content match
    clear_pending/0          — clear in-memory pending entries (test helper)
  """

  use GenServer

  require Logger

  alias ClaudeCode.Utils.SessionStorage

  @max_history_items 100
  @max_pasted_content_length 1024
  @history_file "history.jsonl"

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Start the History server (called from the supervision tree or lazily).
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Queue a history entry for async flush.

  `entry` may be:
    - a plain string (becomes `%{display: entry, pasted_contents: %{}}`)
    - a map with at least `:display` key

  No-op when `CLAUDE_CODE_SKIP_PROMPT_HISTORY=1` is set.
  """
  @spec add_to_history(String.t() | map()) :: :ok
  def add_to_history(entry) do
    if skip_history?() do
      :ok
    else
      GenServer.cast(server(), {:add, normalize_entry(entry)})
    end
  end

  @doc """
  Remove the most recently added history entry (ESC-to-rewind).

  Fast path: pops from the pending buffer.
  Slow path: adds the timestamp to a skip-set so the flushed entry is
  filtered on the next read.
  """
  @spec remove_last_from_history() :: :ok
  def remove_last_from_history do
    GenServer.cast(server(), :remove_last)
  end

  @doc """
  Return history entries for `project` (defaults to cwd), most-recent-first.

  Current-session entries come first; then other sessions sorted by time.
  Deduplicates by display string within the window of @max_history_items.
  """
  @spec get_history(keyword()) :: {:ok, [map()]} | {:error, term()}
  def get_history(opts \\ []) do
    project = Keyword.get(opts, :project) || File.cwd!()
    session_id = Keyword.get(opts, :session_id) || current_session_id()

    GenServer.call(server(), {:get_history, project, session_id})
  end

  @doc """
  Search history entries by substring match on the display string.

  Returns up to `limit` matching entries (default 20), most-recent-first.
  """
  @spec search_history(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def search_history(query, opts \\ []) do
    project = Keyword.get(opts, :project) || File.cwd!()
    limit = Keyword.get(opts, :limit, 20)
    session_id = Keyword.get(opts, :session_id) || current_session_id()

    GenServer.call(server(), {:search, project, session_id, query, limit})
  end

  @doc """
  Open an interactive session picker for --resume.

  Returns `{:ok, session_id}` when the user selects a session, or
  `{:error, :no_sessions}` / `{:error, :cancelled}`.

  Options:
    cwd:    project directory (defaults to File.cwd!())
    query:  pre-filled search string
  """
  @spec pick_session(keyword()) :: {:ok, String.t()} | {:error, :no_sessions | :cancelled}
  def pick_session(opts \\ []) do
    cwd = Keyword.get(opts, :cwd) || File.cwd!()
    initial_query = Keyword.get(opts, :query, "")

    sessions = SessionStorage.list_sessions(cwd, limit: 50)

    if sessions == [] do
      {:error, :no_sessions}
    else
      render_session_picker(sessions, initial_query)
    end
  end

  @doc """
  Clear pending in-memory entries and the skip-set. Intended for tests.
  """
  @spec clear_pending() :: :ok
  def clear_pending do
    GenServer.call(server(), :clear_pending)
  end

  # ── GenServer callbacks ────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    state = %{
      pending: [],
      last_added: nil,
      # Timestamps of entries already flushed but that should be skipped
      skipped_timestamps: MapSet.new(),
      flush_timer: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:add, entry}, state) do
    log_entry = %{
      display: entry[:display] || "",
      pasted_contents: entry[:pasted_contents] || %{},
      timestamp: System.system_time(:millisecond),
      project: File.cwd!(),
      session_id: current_session_id()
    }

    state = %{
      state
      | pending: state.pending ++ [log_entry],
        last_added: log_entry
    }

    state = schedule_flush(state)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:remove_last, %{last_added: nil} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_cast(:remove_last, state) do
    entry = state.last_added
    state = %{state | last_added: nil}

    idx = Enum.find_index(state.pending, &(&1 == entry))

    state =
      if idx != nil do
        %{state | pending: List.delete_at(state.pending, idx)}
      else
        # Already flushed — add to skip-set
        %{state | skipped_timestamps: MapSet.put(state.skipped_timestamps, entry.timestamp)}
      end

    {:noreply, state}
  end

  @impl true
  def handle_call({:get_history, project, session_id}, _from, state) do
    result = load_and_filter_history(project, session_id, state)
    {:reply, result, state}
  end

  @impl true
  def handle_call({:search, project, session_id, query, limit}, _from, state) do
    case load_and_filter_history(project, session_id, state) do
      {:ok, entries} ->
        matched =
          entries
          |> Enum.filter(fn e ->
            String.contains?(String.downcase(e[:display] || ""), String.downcase(query))
          end)
          |> Enum.take(limit)

        {:reply, {:ok, matched}, state}

      err ->
        {:reply, err, state}
    end
  end

  @impl true
  def handle_call(:clear_pending, _from, state) do
    state = %{state | pending: [], last_added: nil, skipped_timestamps: MapSet.new()}
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:flush, state) do
    do_flush(state.pending)
    state = %{state | pending: [], flush_timer: nil}
    {:noreply, state}
  end

  # ── Picker UI ──────────────────────────────────────────────────────────

  # Simple line-based picker; a real TUI (e.g. via Owl) can replace this.
  defp render_session_picker(sessions, _initial_query) do
    IO.puts("\nRecent sessions (enter number to resume, q to cancel):\n")

    sessions
    |> Enum.with_index(1)
    |> Enum.each(fn {s, i} ->
      title = s[:title] || s[:first_prompt] || "(no title)"
      date = format_date(s[:updated_at])
      short_title = String.slice(title, 0, 60)
      IO.puts("  #{i}. [#{date}] #{short_title}")
    end)

    IO.write("\nChoice: ")

    case IO.gets("") do
      :eof ->
        {:error, :cancelled}

      {:error, _} ->
        {:error, :cancelled}

      input ->
        input = String.trim(input)

        cond do
          input in ["q", "Q", "quit", "exit", ""] ->
            {:error, :cancelled}

          true ->
            case Integer.parse(input) do
              {n, ""} when n >= 1 and n <= length(sessions) ->
                session = Enum.at(sessions, n - 1)
                {:ok, session.session_id}

              _ ->
                IO.puts("Invalid choice.")
                {:error, :cancelled}
            end
        end
    end
  end

  defp format_date(nil), do: "unknown"

  defp format_date(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  rescue
    _ -> inspect(dt)
  end

  # ── History load helpers ───────────────────────────────────────────────

  defp load_and_filter_history(project, session_id, state) do
    history_path = history_file_path()

    # Pending entries (newest first, current project only)
    pending_entries =
      state.pending
      |> Enum.filter(&(&1[:project] == project))
      |> Enum.reverse()

    disk_entries =
      case read_history_file_reversed(history_path) do
        {:ok, entries} ->
          entries
          |> Enum.reject(fn e ->
            # Filter skipped timestamps
            MapSet.member?(state.skipped_timestamps, e[:timestamp])
          end)
          |> Enum.filter(&(&1[:project] == project))

        {:error, :enoent} ->
          []

        {:error, reason} ->
          Logger.warning("Failed to read history: #{inspect(reason)}")
          []
      end

    # Sort: current-session entries first, then other sessions, dedup by display
    current_session = Enum.filter(disk_entries, &(&1[:session_id] == session_id))
    other_sessions = Enum.reject(disk_entries, &(&1[:session_id] == session_id))

    all_entries = pending_entries ++ current_session ++ other_sessions

    deduped =
      all_entries
      |> Enum.reduce({[], MapSet.new()}, fn entry, {acc, seen} ->
        display = entry[:display] || ""

        if MapSet.member?(seen, display) || length(acc) >= @max_history_items do
          {acc, seen}
        else
          {acc ++ [entry], MapSet.put(seen, display)}
        end
      end)
      |> elem(0)

    {:ok, deduped}
  end

  # Read the history JSONL file in reverse line order (newest first).
  defp read_history_file_reversed(path) do
    case File.read(path) do
      {:ok, content} ->
        entries =
          content
          |> String.split("\n", trim: true)
          |> Enum.reverse()
          |> Enum.flat_map(fn line ->
            case Jason.decode(line) do
              {:ok, entry} ->
                [%{
                  display: entry["display"] || "",
                  pasted_contents: entry["pastedContents"] || %{},
                  timestamp: entry["timestamp"],
                  project: entry["project"],
                  session_id: entry["sessionId"]
                }]

              {:error, _} ->
                []
            end
          end)

        {:ok, entries}

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── Flush helpers ──────────────────────────────────────────────────────

  defp schedule_flush(%{flush_timer: nil} = state) do
    timer = Process.send_after(self(), :flush, 500)
    %{state | flush_timer: timer}
  end

  defp schedule_flush(state), do: state

  defp do_flush([]), do: :ok

  defp do_flush(entries) do
    path = history_file_path()

    with :ok <- File.mkdir_p(Path.dirname(path)) do
      lines =
        entries
        |> Enum.map(fn entry ->
          js_entry = %{
            "display" => entry[:display],
            "pastedContents" => entry[:pasted_contents] || %{},
            "timestamp" => entry[:timestamp],
            "project" => entry[:project],
            "sessionId" => entry[:session_id]
          }

          Jason.encode!(js_entry) <> "\n"
        end)
        |> IO.iodata_to_binary()

      case File.write(path, lines, [:append]) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to write history: #{inspect(reason)}")
      end
    end
  end

  # ── Misc helpers ───────────────────────────────────────────────────────

  defp history_file_path do
    claude_home = System.get_env("CLAUDE_CONFIG_DIR") || Path.join(System.user_home!(), ".claude")
    Path.join(claude_home, @history_file)
  end

  defp current_session_id do
    # In a real integration this comes from the running Session process.
    # Fall back to a process-dict value set by Session.start/1.
    Process.get(:claude_session_id) || "unknown"
  end

  defp skip_history? do
    System.get_env("CLAUDE_CODE_SKIP_PROMPT_HISTORY") == "1"
  end

  defp normalize_entry(text) when is_binary(text) do
    %{display: text, pasted_contents: %{}}
  end

  defp normalize_entry(map) when is_map(map) do
    Map.put_new(map, :pasted_contents, %{})
  end

  # Lazy server start: if the GenServer is not running, start it transiently.
  defp server do
    case Process.whereis(__MODULE__) do
      nil ->
        {:ok, pid} = start_link()
        pid

      pid ->
        pid
    end
  end
end
