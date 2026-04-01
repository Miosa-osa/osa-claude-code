defmodule ClaudeCode.Bridge.Pointer do
  @moduledoc """
  Crash-recovery pointer for Remote Control sessions.

  Ported from: src/bridge/bridgePointer.ts

  Written immediately after a bridge session is created, periodically
  refreshed, and cleared on clean shutdown. If the process dies unclean
  (crash, kill -9, terminal closed), the pointer persists so `claude
  remote-control --continue` can resume the session.

  ## Staleness

  Staleness is checked against the file's mtime (not an embedded timestamp).
  A periodic re-write with the same content bumps the mtime, serving as a
  refresh signal. Pointers older than `@ttl_ms` (4 h) are treated as stale
  and deleted.

  ## Per-directory scoping

  Each working directory has its own pointer file so two concurrent bridges
  in different repos don't clobber each other.
  """

  require Logger

  @ttl_ms 4 * 60 * 60 * 1_000
  @max_worktree_fanout 50

  @type pointer :: %{
          session_id: String.t(),
          environment_id: String.t(),
          source: :standalone | :repl
        }

  @type pointer_with_age :: pointer() | %{age_ms: non_neg_integer()}

  # ---------------------------------------------------------------------------
  # Path helpers
  # ---------------------------------------------------------------------------

  @doc "Absolute path to the bridge pointer file for the given working directory."
  @spec pointer_path(String.t()) :: String.t()
  def pointer_path(dir) do
    Path.join([
      ClaudeCode.SessionStorage.projects_dir(),
      ClaudeCode.SessionStorage.sanitize_path(dir),
      "bridge-pointer.json"
    ])
  end

  # ---------------------------------------------------------------------------
  # Write / refresh
  # ---------------------------------------------------------------------------

  @doc """
  Write the pointer file. Also used to refresh mtime during long sessions.

  Best-effort — a crash-recovery file must never itself cause a crash.
  Logs and swallows on error.
  """
  @spec write(String.t(), pointer()) :: :ok
  def write(dir, pointer) do
    path = pointer_path(dir)

    try do
      File.mkdir_p!(Path.dirname(path))

      content =
        Jason.encode!(%{
          sessionId: pointer.session_id,
          environmentId: pointer.environment_id,
          source: Atom.to_string(pointer.source)
        })

      File.write!(path, content)
      Logger.debug("[bridge:pointer] wrote #{path}")
      :ok
    rescue
      e ->
        Logger.warning("[bridge:pointer] write failed: #{Exception.message(e)}")
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Read
  # ---------------------------------------------------------------------------

  @doc """
  Read the pointer and its age (ms since last write).

  Returns `{:ok, pointer_with_age}` or `{:error, :not_found | :stale | :invalid}`.
  Stale/invalid pointers are deleted so they don't keep re-prompting.
  """
  @spec read(String.t()) :: {:ok, pointer_with_age()} | {:error, atom()}
  def read(dir) do
    path = pointer_path(dir)

    with {:ok, stat} <- File.stat(path, time: :posix),
         {:ok, raw} <- File.read(path),
         {:ok, parsed} <- Jason.decode(raw),
         {:ok, pointer} <- validate_schema(parsed) do
      mtime_ms = stat.mtime * 1_000
      age_ms = max(0, :os.system_time(:millisecond) - mtime_ms)

      if age_ms > @ttl_ms do
        Logger.debug("[bridge:pointer] stale (>4h mtime), clearing: #{path}")
        clear(dir)
        {:error, :stale}
      else
        {:ok, Map.put(pointer, :age_ms, age_ms)}
      end
    else
      {:error, :enoent} ->
        {:error, :not_found}

      {:error, :invalid_schema} ->
        Logger.debug("[bridge:pointer] invalid schema, clearing: #{path}")
        clear(dir)
        {:error, :invalid}

      {:error, _reason} ->
        {:error, :not_found}
    end
  end

  @doc """
  Worktree-aware read for `--continue`.

  Fast path: checks `dir` first. If that misses, fans out to git worktree
  siblings (up to `@max_worktree_fanout`) and returns the freshest pointer.
  Returns `{:ok, pointer_with_age, found_dir}` or `{:error, :not_found}`.
  """
  @spec read_across_worktrees(String.t()) ::
          {:ok, pointer_with_age(), String.t()} | {:error, :not_found}
  def read_across_worktrees(dir) do
    # Fast path: current dir
    case read(dir) do
      {:ok, pointer} ->
        {:ok, pointer, dir}

      {:error, _} ->
        worktrees = ClaudeCode.Git.worktree_paths(dir)

        if length(worktrees) <= 1 do
          {:error, :not_found}
        else
          capped = Enum.take(worktrees, @max_worktree_fanout)

          if length(capped) > @max_worktree_fanout do
            Logger.debug(
              "[bridge:pointer] #{length(capped)} worktrees exceeds fanout cap #{@max_worktree_fanout}, skipping"
            )

            {:error, :not_found}
          else
            dir_key = ClaudeCode.SessionStorage.sanitize_path(dir)
            candidates = Enum.reject(capped, fn wt ->
              ClaudeCode.SessionStorage.sanitize_path(wt) == dir_key
            end)

            results =
              candidates
              |> Task.async_stream(fn wt ->
                case read(wt) do
                  {:ok, pointer} -> {:ok, pointer, wt}
                  _ -> :skip
                end
              end, ordered: false, timeout: 5_000)
              |> Enum.flat_map(fn
                {:ok, {:ok, pointer, wt}} -> [{pointer, wt}]
                _ -> []
              end)

            case Enum.min_by(results, fn {p, _wt} -> p.age_ms end, fn -> nil end) do
              nil ->
                {:error, :not_found}

              {pointer, wt} ->
                Logger.debug(
                  "[bridge:pointer] fanout found pointer in worktree #{wt} (age_ms=#{pointer.age_ms})"
                )

                {:ok, pointer, wt}
            end
          end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Clear
  # ---------------------------------------------------------------------------

  @doc """
  Delete the pointer file. Idempotent — ENOENT is expected on clean shutdown.
  """
  @spec clear(String.t()) :: :ok
  def clear(dir) do
    path = pointer_path(dir)

    case File.rm(path) do
      :ok ->
        Logger.debug("[bridge:pointer] cleared #{path}")
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("[bridge:pointer] clear failed: #{inspect(reason)}")
        :ok
    end
  end

  @doc "TTL in milliseconds for bridge pointer staleness checks."
  @spec ttl_ms() :: non_neg_integer()
  def ttl_ms, do: @ttl_ms

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp validate_schema(%{"sessionId" => sid, "environmentId" => eid, "source" => src})
       when is_binary(sid) and is_binary(eid) and src in ["standalone", "repl"] do
    {:ok,
     %{
       session_id: sid,
       environment_id: eid,
       source: String.to_atom(src)
     }}
  end

  defp validate_schema(_), do: {:error, :invalid_schema}
end
