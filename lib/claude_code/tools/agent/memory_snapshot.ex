defmodule ClaudeCode.Tools.Agent.MemorySnapshot do
  @moduledoc """
  Agent memory snapshot management.

  Ported from: src/tools/AgentTool/agentMemorySnapshot.ts

  Project owners can publish a "snapshot" of agent memory to the repository
  (under `.claude/agent-memory-snapshots/<agentType>/snapshot.json` + `*.md`
  files) so that agents bootstrapped in a clean environment start with a
  curated knowledge base rather than empty memory.

  This module handles:
  - **Checking** whether a snapshot exists and whether it is newer than the
    last synchronisation.
  - **Initialising** local memory from a snapshot on first use.
  - **Replacing** existing local memory with a newer snapshot.
  - **Marking** the current snapshot as synced without changing local memory
    (when the user opts to keep their customisations).

  ## Flow

  ```
  check_snapshot(agent_type, scope)
    → :none            — no snapshot, nothing to do
    → :initialize      — no local memory yet; call initialize_from_snapshot/3
    → :prompt_update   — snapshot is newer; call replace_from_snapshot/3 or
                         mark_synced/3
  ```

  ## Snapshot layout

  ```
  .claude/agent-memory-snapshots/<agentType>/
  ├── snapshot.json      { "updatedAt": "ISO-8601 timestamp" }
  ├── MEMORY.md          primary memory content
  └── *.md               additional memory files
  ```
  """

  alias ClaudeCode.Tools.Agent.Memory

  @snapshot_base "agent-memory-snapshots"
  @snapshot_json "snapshot.json"
  @synced_json ".snapshot-synced.json"

  @type check_result ::
          {:none}
          | {:initialize, snapshot_timestamp :: String.t()}
          | {:prompt_update, snapshot_timestamp :: String.t()}

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Check whether a snapshot exists and whether local memory is up-to-date.

  Returns `{:none}`, `{:initialize, timestamp}`, or `{:prompt_update, timestamp}`.
  """
  @spec check_snapshot(String.t(), Memory.scope()) :: check_result()
  def check_snapshot(agent_type, scope) do
    snapshot_meta = read_json_file(snapshot_json_path(agent_type))

    case snapshot_meta do
      nil ->
        {:none}

      %{"updatedAt" => updated_at} ->
        local_mem_dir = Memory.dir(agent_type, scope)

        if has_local_memory?(local_mem_dir) do
          synced_meta = read_json_file(synced_json_path(agent_type, scope))

          stale? =
            case synced_meta do
              nil ->
                true

              %{"syncedFrom" => synced_from} ->
                compare_timestamps(updated_at, synced_from) == :after
            end

          if stale? do
            {:prompt_update, updated_at}
          else
            {:none}
          end
        else
          {:initialize, updated_at}
        end

      _ ->
        {:none}
    end
  end

  @doc """
  Initialise local agent memory from a snapshot.

  Copies all non-`snapshot.json` files from the snapshot directory to
  `Memory.dir(agent_type, scope)` and writes a `synced` marker.
  """
  @spec initialize_from_snapshot(String.t(), Memory.scope(), String.t()) :: :ok
  def initialize_from_snapshot(agent_type, scope, snapshot_timestamp) do
    copy_snapshot_to_local(agent_type, scope)
    save_synced_meta(agent_type, scope, snapshot_timestamp)
  end

  @doc """
  Replace existing local memory with the snapshot.

  Removes existing `*.md` files from the local memory directory first to
  avoid orphaned files, then copies the snapshot.
  """
  @spec replace_from_snapshot(String.t(), Memory.scope(), String.t()) :: :ok
  def replace_from_snapshot(agent_type, scope, snapshot_timestamp) do
    local_dir = Memory.dir(agent_type, scope)

    # Remove existing .md files
    case File.ls(local_dir) do
      {:ok, files} ->
        Enum.each(files, fn name ->
          if String.ends_with?(name, ".md") do
            File.rm(Path.join(local_dir, name))
          end
        end)

      {:error, _} ->
        :ok
    end

    copy_snapshot_to_local(agent_type, scope)
    save_synced_meta(agent_type, scope, snapshot_timestamp)
  end

  @doc """
  Mark the current snapshot as synced without changing local memory.

  Call this when the agent has newer customisations that should not be
  overwritten, but you still want to record that you've acknowledged the
  snapshot.
  """
  @spec mark_synced(String.t(), Memory.scope(), String.t()) :: :ok
  def mark_synced(agent_type, scope, snapshot_timestamp) do
    save_synced_meta(agent_type, scope, snapshot_timestamp)
  end

  # ── Private: path helpers ────────────────────────────────────────────────

  defp snapshot_dir(agent_type) do
    cwd = File.cwd!()
    Path.join([cwd, ".claude", @snapshot_base, agent_type])
  end

  defp snapshot_json_path(agent_type) do
    Path.join(snapshot_dir(agent_type), @snapshot_json)
  end

  defp synced_json_path(agent_type, scope) do
    Path.join(Memory.dir(agent_type, scope), @synced_json)
  end

  # ── Private: I/O helpers ─────────────────────────────────────────────────

  defp read_json_file(path) do
    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, map} -> map
          _ -> nil
        end

      {:error, _} ->
        nil
    end
  end

  defp has_local_memory?(local_dir) do
    case File.ls(local_dir) do
      {:ok, files} -> Enum.any?(files, &String.ends_with?(&1, ".md"))
      {:error, _} -> false
    end
  end

  defp copy_snapshot_to_local(agent_type, scope) do
    snapshot_dir = snapshot_dir(agent_type)
    local_dir = Memory.dir(agent_type, scope)

    File.mkdir_p!(local_dir)

    case File.ls(snapshot_dir) do
      {:ok, files} ->
        Enum.each(files, fn name ->
          if name != @snapshot_json do
            src = Path.join(snapshot_dir, name)

            case File.stat(src) do
              {:ok, %File.Stat{type: :regular}} ->
                dst = Path.join(local_dir, name)

                case File.copy(src, dst) do
                  {:ok, _} -> :ok
                  {:error, reason} -> log_debug("Failed to copy #{src} → #{dst}: #{reason}")
                end

              _ ->
                :ok
            end
          end
        end)

      {:error, reason} ->
        log_debug("Failed to list snapshot dir #{snapshot_dir}: #{reason}")
    end
  end

  defp save_synced_meta(agent_type, scope, snapshot_timestamp) do
    local_dir = Memory.dir(agent_type, scope)
    File.mkdir_p!(local_dir)

    synced_path = synced_json_path(agent_type, scope)
    payload = Jason.encode!(%{"syncedFrom" => snapshot_timestamp})

    case File.write(synced_path, payload) do
      :ok -> :ok
      {:error, reason} -> log_debug("Failed to write synced meta to #{synced_path}: #{reason}")
    end
  end

  # ── Private: timestamp comparison ────────────────────────────────────────

  # Compare two ISO-8601 timestamp strings.
  # Returns :before, :equal, or :after (relative to t2).
  defp compare_timestamps(t1, t2) do
    case {parse_datetime(t1), parse_datetime(t2)} do
      {dt1, dt2} when not is_nil(dt1) and not is_nil(dt2) ->
        case DateTime.compare(dt1, dt2) do
          :gt -> :after
          :eq -> :equal
          :lt -> :before
        end

      _ ->
        # Fallback: lexicographic comparison (ISO-8601 is lexicographically sortable)
        cond do
          t1 > t2 -> :after
          t1 == t2 -> :equal
          true -> :before
        end
    end
  end

  defp parse_datetime(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil

  defp log_debug(msg) do
    require Logger
    Logger.debug("[Agent.MemorySnapshot] #{msg}")
  end
end
