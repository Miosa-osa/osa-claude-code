defmodule ClaudeCode.Utils.AgentMemorySnapshot do
  @moduledoc """
  Agent memory snapshot sync utility.

  Ported from: src/tools/AgentTool/agentMemorySnapshot.ts

  ## Overview

  When a project has agent-type-specific memory files committed under
  `.claude/agent-memory-snapshots/<agent_type>/`, those files are
  "frozen" snapshots meant to pre-seed a fresh agent's working memory
  with curated knowledge.

  Before any new sub-agent starts, `maybe_sync/2` checks:

  1. Does a snapshot directory exist for this agent type in the CWD?
  2. Is the snapshot *newer* than what was last synced to the agent's local
     memory directory?

  If both conditions hold, the snapshot files are copied into the agent's
  per-scope memory directory, overwriting stale copies.

  ## Directory layout

  ```
  <cwd>/
  └── .claude/
      └── agent-memory-snapshots/
          └── <agent_type>/
              ├── snapshot.json          ← metadata (updatedAt timestamp)
              ├── <memory_file_1>.md
              └── ...
  ```

  The agent's writable local memory directory lives at:

  ```
  ~/.claude/agent-memory/<agent_type>/           (user scope)
  <cwd>/.claude/agent-memory/<agent_type>/       (project scope)
  <cwd>/.claude/agent-memory-local/<agent_type>/ (local scope)
  ```

  ## Scope

  The default scope is `:project` — agent memory snapshots are per-project.
  Pass `scope: :user` to sync into the user-global memory directory.
  """

  require Logger

  @snapshot_dir_name "agent-memory-snapshots"
  @snapshot_json "snapshot.json"
  @synced_json ".snapshot-synced.json"

  @type scope :: :user | :project | :local

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Sync the agent memory snapshot for `agent_type` into `working_dir` if a
  newer snapshot exists.

  Returns `:ok` whether or not a sync was performed.  Errors are logged but
  not propagated — a missing snapshot should never abort agent spawning.
  """
  @spec maybe_sync(String.t(), String.t(), scope()) :: :ok
  def maybe_sync(agent_type, working_dir, scope \\ :project) do
    snapshot_dir = snapshot_dir_for_agent(agent_type, working_dir)
    snapshot_meta_path = Path.join(snapshot_dir, @snapshot_json)

    with {:ok, snapshot_meta} <- read_json(snapshot_meta_path),
         snapshot_updated_at = Map.get(snapshot_meta, "updatedAt"),
         true <- is_binary(snapshot_updated_at),
         local_dir = agent_memory_dir(agent_type, scope, working_dir),
         synced_path = Path.join(local_dir, @synced_json),
         false <- already_synced?(synced_path, snapshot_updated_at) do
      Logger.debug(
        "[AgentMemorySnapshot] Syncing snapshot for #{agent_type} from #{snapshot_dir}"
      )

      copy_snapshot_to_local(snapshot_dir, local_dir, agent_type)
      save_synced_meta(synced_path, snapshot_updated_at, agent_type)
    else
      _ ->
        # Snapshot doesn't exist, is invalid, or already synced — nothing to do.
        :ok
    end

    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp snapshot_dir_for_agent(agent_type, cwd) do
    safe_type = String.replace(agent_type, ":", "-")
    Path.join([cwd, ".claude", @snapshot_dir_name, safe_type])
  end

  defp agent_memory_dir(agent_type, :project, cwd) do
    safe_type = String.replace(agent_type, ":", "-")
    Path.join([cwd, ".claude", "agent-memory", safe_type])
  end

  defp agent_memory_dir(agent_type, :local, cwd) do
    safe_type = String.replace(agent_type, ":", "-")

    case System.get_env("CLAUDE_CODE_REMOTE_MEMORY_DIR") do
      nil ->
        Path.join([cwd, ".claude", "agent-memory-local", safe_type])

      remote_dir ->
        project_slug =
          cwd |> Path.expand() |> String.replace(~r|[^a-zA-Z0-9_\-]|, "-") |> String.downcase()

        Path.join([remote_dir, "projects", project_slug, "agent-memory-local", safe_type])
    end
  end

  defp agent_memory_dir(agent_type, :user, _cwd) do
    safe_type = String.replace(agent_type, ":", "-")
    home = System.get_env("HOME", "/tmp")
    Path.join([home, ".claude", "agent-memory", safe_type])
  end

  defp already_synced?(synced_path, snapshot_updated_at) do
    case read_json(synced_path) do
      {:ok, %{"syncedFrom" => ts}} -> ts == snapshot_updated_at
      _ -> false
    end
  end

  defp copy_snapshot_to_local(snapshot_dir, local_dir, agent_type) do
    with :ok <- File.mkdir_p(local_dir),
         {:ok, files} <- File.ls(snapshot_dir) do
      Enum.each(files, fn file ->
        if file != @snapshot_json and not String.starts_with?(file, ".") do
          src = Path.join(snapshot_dir, file)
          dst = Path.join(local_dir, file)

          case File.copy(src, dst) do
            {:ok, _} -> :ok
            {:error, reason} ->
              Logger.warning(
                "[AgentMemorySnapshot] Failed to copy #{file} for #{agent_type}: #{reason}"
              )
          end
        end
      end)
    else
      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[AgentMemorySnapshot] Failed to list snapshot dir #{snapshot_dir}: #{reason}"
        )
    end
  end

  defp save_synced_meta(synced_path, snapshot_updated_at, agent_type) do
    meta = %{"syncedFrom" => snapshot_updated_at}

    with :ok <- File.mkdir_p(Path.dirname(synced_path)),
         {:ok, json} <- Jason.encode(meta),
         :ok <- File.write(synced_path, json) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "[AgentMemorySnapshot] Failed to save sync metadata for #{agent_type}: #{reason}"
        )

        :ok
    end
  end

  defp read_json(path) do
    with {:ok, content} <- File.read(path),
         {:ok, decoded} <- Jason.decode(content) do
      {:ok, decoded}
    else
      _ -> {:error, :not_found}
    end
  end
end
