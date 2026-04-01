defmodule ClaudeCode.Services.AutoDream do
  @moduledoc """
  Background memory consolidation — fire the dream consolidation prompt as a
  forked subagent when the time-gate passes AND enough sessions have accumulated
  since the last consolidation.

  Ported from:
  - src/services/autoDream/autoDream.ts
  - src/services/autoDream/consolidationPrompt.ts
  - src/services/autoDream/consolidationLock.ts
  - src/services/autoDream/config.ts

  ## Gate order (cheapest first)

  1. **Time**: hours since `last_consolidated_at` >= `min_hours` (one stat)
  2. **Sessions**: transcript count with mtime > `last_consolidated_at` >= `min_sessions`
  3. **Lock**: no other process mid-consolidation

  ## Lock mechanism

  The lock file lives at `<memory_dir>/.consolidate-lock`.  Its mtime IS
  `last_consolidated_at`.  The body is the holder's OS PID.

  - Acquire: write PID → mtime = now.  Returns prior mtime for rollback.
  - Failure → `rollback_consolidation_lock/2` rewinds mtime.
  - Crash → mtime stuck, dead PID → next process reclaims.
  """

  require Logger

  alias ClaudeCode.Memory.Memdir

  @lock_file ".consolidate-lock"
  # Stale past this even if the PID is live (PID reuse guard).
  @holder_stale_ms 3_600_000

  @default_config %{min_hours: 24, min_sessions: 5}

  # ── Configuration ─────────────────────────────────────────────────────────────

  @doc """
  Whether background memory consolidation should run.

  Controlled by the `CLAUDE_CODE_AUTO_DREAM` env var (`1`/`true` to enable).
  Default: disabled (the feature flag gates it in production).
  """
  @spec auto_dream_enabled?() :: boolean()
  def auto_dream_enabled? do
    System.get_env("CLAUDE_CODE_AUTO_DREAM") in ["1", "true"]
  end

  @doc "Returns the default consolidation scheduling configuration."
  @spec default_config() :: map()
  def default_config, do: @default_config

  # ── Consolidation prompt ──────────────────────────────────────────────────────

  @doc """
  Build the dream consolidation prompt injected into the forked subagent.

  `memory_root` is the auto-memory directory path.
  `transcript_dir` is the session transcripts directory.
  `extra` is appended after the main instructions (used to list session IDs and
  tool-constraint reminders for the automated auto-dream path).
  """
  @spec build_consolidation_prompt(String.t(), String.t(), String.t()) :: String.t()
  def build_consolidation_prompt(memory_root, transcript_dir, extra \\ "") do
    entrypoint = Memdir.entrypoint_name()
    max_lines = Memdir.max_entrypoint_lines()
    dir_guidance = Memdir.dir_exists_guidance()

    extra_section =
      if extra != "" and String.trim(extra) != "" do
        "\n\n## Additional context\n\n#{extra}"
      else
        ""
      end

    """
    # Dream: Memory Consolidation

    You are performing a dream — a reflective pass over your memory files. Synthesize what you've learned recently into durable, well-organized memories so that future sessions can orient quickly.

    Memory directory: `#{memory_root}`
    #{dir_guidance}

    Session transcripts: `#{transcript_dir}` (large JSONL files — grep narrowly, don't read whole files)

    ---

    ## Phase 1 — Orient

    - `ls` the memory directory to see what already exists
    - Read `#{entrypoint}` to understand the current index
    - Skim existing topic files so you improve them rather than creating duplicates
    - If `logs/` or `sessions/` subdirectories exist (assistant-mode layout), review recent entries there

    ## Phase 2 — Gather recent signal

    Look for new information worth persisting. Sources in rough priority order:

    1. **Daily logs** (`logs/YYYY/MM/YYYY-MM-DD.md`) if present — these are the append-only stream
    2. **Existing memories that drifted** — facts that contradict something you see in the codebase now
    3. **Transcript search** — if you need specific context (e.g., "what was the error message from yesterday's build failure?"), grep the JSONL transcripts for narrow terms:
       `grep -rn "<narrow term>" #{transcript_dir}/ --include="*.jsonl" | tail -50`

    Don't exhaustively read transcripts. Look only for things you already suspect matter.

    ## Phase 3 — Consolidate

    For each thing worth remembering, write or update a memory file at the top level of the memory directory. Use the memory file format and type conventions from your system prompt's auto-memory section — it's the source of truth for what to save, how to structure it, and what NOT to save.

    Focus on:
    - Merging new signal into existing topic files rather than creating near-duplicates
    - Converting relative dates ("yesterday", "last week") to absolute dates so they remain interpretable after time passes
    - Deleting contradicted facts — if today's investigation disproves an old memory, fix it at the source

    ## Phase 4 — Prune and index

    Update `#{entrypoint}` so it stays under #{max_lines} lines AND under ~25KB. It's an **index**, not a dump — each entry should be one line under ~150 characters: `- [Title](file.md) — one-line hook`. Never write memory content directly into it.

    - Remove pointers to memories that are now stale, wrong, or superseded
    - Demote verbose entries: if an index line is over ~200 chars, it's carrying content that belongs in the topic file — shorten the line, move the detail
    - Add pointers to newly important memories
    - Resolve contradictions — if two files disagree, fix the wrong one

    ---

    Return a brief summary of what you consolidated, updated, or pruned. If nothing changed (memories are already tight), say so.#{extra_section}
    """
  end

  # ── Lock file management ──────────────────────────────────────────────────────

  @doc """
  Returns the mtime (Unix ms) of the consolidation lock file.

  Returns `0` when the lock file does not exist, meaning consolidation has
  never run.
  """
  @spec read_last_consolidated_at(String.t()) :: {:ok, integer()} | {:error, term()}
  def read_last_consolidated_at(memory_dir) do
    path = lock_path(memory_dir)

    case File.stat(path, time: :posix) do
      {:ok, stat} -> {:ok, stat.mtime * 1000}
      {:error, :enoent} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Try to acquire the consolidation lock.

  Returns `{:ok, prior_mtime_ms}` on success (prior mtime is used for
  rollback if the consolidation fails), `{:ok, :locked}` when another live
  process holds the lock, or `{:error, reason}` on unexpected errors.
  """
  @spec try_acquire_consolidation_lock(String.t()) ::
          {:ok, integer() | :locked} | {:error, term()}
  def try_acquire_consolidation_lock(memory_dir) do
    path = lock_path(memory_dir)

    {mtime_ms, holder_pid} =
      case {File.stat(path, time: :posix), File.read(path)} do
        {{:ok, stat}, {:ok, content}} ->
          pid =
            case Integer.parse(String.trim(content)) do
              {n, _} -> n
              :error -> nil
            end

          {stat.mtime * 1000, pid}

        _ ->
          {nil, nil}
      end

    # When the lock file is fresh AND the holder process is still running,
    # bail out early rather than reclaiming.
    lock_held? =
      mtime_ms != nil and
        :os.system_time(:millisecond) - mtime_ms < @holder_stale_ms and
        holder_pid != nil and
        process_running?(holder_pid)

    if lock_held? do
      Logger.debug("[AutoDream] lock held by live PID #{holder_pid}")
      {:ok, :locked}
    else
      # Reclaim or create the lock.
      with :ok <- File.mkdir_p(memory_dir),
           :ok <- File.write(path, "#{:os.getpid()}") do
        # Race: two reclaimers both write → last wins.  Loser bails on re-read.
        own_pid = "#{:os.getpid()}"

        case File.read(path) do
          {:ok, content} when is_binary(content) ->
            if String.trim(content) == own_pid do
              {:ok, mtime_ms || 0}
            else
              {:ok, :locked}
            end

          _ ->
            {:ok, :locked}
        end
      end
    end
  end

  @doc """
  Rewind the lock file mtime to `prior_mtime_ms` after a failed consolidation.

  When `prior_mtime_ms` is `0`, removes the lock file (restoring the
  no-file state).  Clears the PID body so our still-running process doesn't
  look like it's holding.
  """
  @spec rollback_consolidation_lock(String.t(), integer()) :: :ok
  def rollback_consolidation_lock(memory_dir, prior_mtime_ms) do
    path = lock_path(memory_dir)

    result =
      if prior_mtime_ms == 0 do
        File.rm(path)
      else
        with :ok <- File.write(path, "") do
          t = prior_mtime_ms / 1000
          :file.change_time(String.to_charlist(path), to_erlang_time(t))
        end
      end

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[AutoDream] rollback failed: #{inspect(reason)} — next trigger delayed to minHours")
        :ok
    end
  end

  @doc """
  Record that a consolidation just completed (optimistic stamp — best-effort).

  Used by the manual `/dream` command; the auto-dream path manages the lock
  directly through `try_acquire_consolidation_lock/1`.
  """
  @spec record_consolidation(String.t()) :: :ok
  def record_consolidation(memory_dir) do
    path = lock_path(memory_dir)

    case File.mkdir_p(memory_dir) do
      :ok ->
        case File.write(path, "#{:os.getpid()}") do
          :ok -> :ok
          {:error, reason} ->
            Logger.warning("[AutoDream] recordConsolidation write failed: #{inspect(reason)}")
            :ok
        end

      {:error, reason} ->
        Logger.warning("[AutoDream] recordConsolidation mkdir failed: #{inspect(reason)}")
        :ok
    end
  end

  @doc """
  List session IDs (JSONL filenames without extension) whose mtime is after
  `since_ms` in the given transcript directory.

  Returns `{:ok, [String.t()]}` or `{:error, term()}`.
  """
  @spec list_sessions_touched_since(String.t(), integer()) ::
          {:ok, [String.t()]} | {:error, term()}
  def list_sessions_touched_since(transcript_dir, since_ms) do
    with {:ok, entries} <- File.ls(transcript_dir) do
      sessions =
        entries
        |> Enum.filter(fn name ->
          String.ends_with?(name, ".jsonl") and
            Regex.match?(~r/^[0-9a-f-]{36}\.jsonl$/, name)
        end)
        |> Enum.filter(fn name ->
          path = Path.join(transcript_dir, name)

          case File.stat(path, time: :posix) do
            {:ok, stat} -> stat.mtime * 1000 > since_ms
            _ -> false
          end
        end)
        |> Enum.map(&Path.rootname/1)

      {:ok, sessions}
    end
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp lock_path(memory_dir), do: Path.join(memory_dir, @lock_file)

  defp process_running?(pid) when is_integer(pid) do
    case :os.type() do
      {:unix, _} ->
        case System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true) do
          {_, 0} -> true
          _ -> false
        end

      _ ->
        # On non-Unix, conservatively assume the process is running.
        true
    end
  end

  defp process_running?(_), do: false

  defp to_erlang_time(posix_seconds) do
    # Convert POSIX seconds to Erlang local time tuple {{Y,M,D},{H,Min,S}}.
    dt = DateTime.from_unix!(round(posix_seconds))
    {{dt.year, dt.month, dt.day}, {dt.hour, dt.minute, dt.second}}
  end
end
