defmodule ClaudeCode.Utils.FileHistory do
  @moduledoc """
  File change tracking across turns for undo / rewind.

  Ported from: src/utils/fileHistory.ts

  ## Overview

  Before Claude writes or edits a file the module creates a versioned backup
  copy. Each "snapshot" captures the state of every tracked file at the time a
  new message begins. Snapshots are keyed by message UUID so individual turns
  can be rewound.

  ## Storage Layout

      ~/.claude/projects/<sanitized_cwd>/<session_id>/file-history/<hash>@v<n>

  The filename is `<sha256_of_path>@v<n>` where `n` is a monotonically
  increasing version counter. Version 1 is the state *before* the first edit
  in this session; version 2 is before the second edit, and so on.

  A `null` backup filename means the file did not exist in that version
  (creation case).

  ## Limits

  At most #{@max_snapshots} snapshots are kept in memory (older ones are
  evicted). The `snapshot_sequence` counter continues beyond the cap so callers
  can detect activity without relying on `length(snapshots)` plateauing.
  """

  require Logger

  @max_snapshots 100
  @backup_subdir "file-history"

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type backup_file_name :: String.t() | nil

  @type file_history_backup :: %{
          backup_file_name: backup_file_name(),
          version: non_neg_integer(),
          backup_time: DateTime.t()
        }

  @type file_history_snapshot :: %{
          message_id: String.t(),
          tracked_file_backups: %{String.t() => file_history_backup()},
          timestamp: DateTime.t()
        }

  @type state :: %{
          snapshots: [file_history_snapshot()],
          tracked_files: MapSet.t(String.t()),
          snapshot_sequence: non_neg_integer(),
          session_id: String.t(),
          cwd: String.t(),
          backup_dir: String.t() | nil
        }

  @type diff_stats :: %{
            files_changed: [String.t()],
            insertions: non_neg_integer(),
            deletions: non_neg_integer()
          }
          | nil

  # ---------------------------------------------------------------------------
  # State constructors
  # ---------------------------------------------------------------------------

  @doc """
  Create a fresh file history state for a new session.
  """
  @spec new(String.t(), String.t()) :: state()
  def new(session_id, cwd) do
    %{
      snapshots: [],
      tracked_files: MapSet.new(),
      snapshot_sequence: 0,
      session_id: session_id,
      cwd: cwd,
      backup_dir: nil
    }
  end

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Track a file edit (or creation) by creating a versioned backup of its
  current contents.

  Must be called **before** the file is written so the pre-edit content is
  captured. If the file does not exist (new file case) a `nil` backup is
  recorded.

  Returns `{:ok, updated_state}`.
  """
  @spec track_edit(state(), String.t(), String.t()) ::
          {:ok, state()} | {:error, term()}
  def track_edit(%{snapshots: []} = state, _file_path, _message_id) do
    # No snapshot exists yet; caller must call make_snapshot/2 first.
    {:ok, state}
  end

  def track_edit(state, file_path, message_id) do
    tracking_path = maybe_shorten_path(file_path, state.cwd)
    most_recent = List.last(state.snapshots)

    if Map.has_key?(most_recent.tracked_file_backups, tracking_path) do
      # Already tracked in this snapshot; do not overwrite v1 backup.
      {:ok, state}
    else
      do_backup_file(state, tracking_path, file_path, message_id)
    end
  end

  @doc """
  Create a new snapshot associated with `message_id`.

  Should be called at the start of each turn before any edits happen. The
  snapshot inherits all current file states from the previous snapshot.
  """
  @spec make_snapshot(state(), String.t()) :: {:ok, state()}
  def make_snapshot(state, message_id) do
    now = DateTime.utc_now()

    # Inherit backed-up files from the previous snapshot (carry forward).
    inherited =
      case List.last(state.snapshots) do
        nil -> %{}
        prev -> prev.tracked_file_backups
      end

    snapshot = %{
      message_id: message_id,
      tracked_file_backups: inherited,
      timestamp: now
    }

    new_snapshots =
      (state.snapshots ++ [snapshot])
      |> trim_snapshots()

    {:ok,
     %{
       state
       | snapshots: new_snapshots,
         snapshot_sequence: state.snapshot_sequence + 1
     }}
  end

  @doc """
  Restore all files to their state at the beginning of the snapshot for
  `message_id`.

  Returns `{:ok, files_restored}` where `files_restored` is a list of
  absolute paths that were restored.
  """
  @spec restore_to_snapshot(state(), String.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  def restore_to_snapshot(state, message_id) do
    case find_snapshot(state.snapshots, message_id) do
      nil ->
        {:error, {:snapshot_not_found, message_id}}

      snapshot ->
        results =
          snapshot.tracked_file_backups
          |> Enum.map(fn {tracking_path, backup} ->
            restore_file(state, tracking_path, backup)
          end)

        errors = Enum.filter(results, fn
          {:error, _} -> true
          _ -> false
        end)

        restored = Enum.flat_map(results, fn
          {:ok, path} -> [path]
          _ -> []
        end)

        if errors == [] do
          {:ok, restored}
        else
          Logger.warning("[FileHistory] #{length(errors)} files failed to restore")
          {:ok, restored}
        end
    end
  end

  @doc """
  Compute a diff between the current file content and the content at
  `message_id`.

  Returns a `diff_stats()` map or `nil` if the snapshot is not found.
  """
  @spec diff_since_snapshot(state(), String.t()) :: diff_stats()
  def diff_since_snapshot(state, message_id) do
    case find_snapshot(state.snapshots, message_id) do
      nil ->
        nil

      snapshot ->
        results =
          snapshot.tracked_file_backups
          |> Enum.flat_map(fn {tracking_path, backup} ->
            compute_file_diff(state, tracking_path, backup)
          end)

        %{
          files_changed: Enum.map(results, & &1.path),
          insertions: Enum.sum(Enum.map(results, & &1.insertions)),
          deletions: Enum.sum(Enum.map(results, & &1.deletions))
        }
    end
  end

  @doc """
  Return whether file history is enabled.

  Respects the `CLAUDE_CODE_DISABLE_FILE_CHECKPOINTING` env var.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    not env_truthy?("CLAUDE_CODE_DISABLE_FILE_CHECKPOINTING")
  end

  @doc """
  Purge backup files for all snapshots older than `cutoff`.

  This is a best-effort cleanup; errors are logged but not returned.
  """
  @spec purge_old_backups(state(), DateTime.t()) :: :ok
  def purge_old_backups(state, cutoff) do
    state.snapshots
    |> Enum.filter(fn s -> DateTime.compare(s.timestamp, cutoff) == :lt end)
    |> Enum.each(fn snapshot ->
      Enum.each(snapshot.tracked_file_backups, fn {_path, backup} ->
        if backup.backup_file_name do
          backup_path = Path.join(backup_dir(state), backup.backup_file_name)

          case File.rm(backup_path) do
            :ok -> :ok
            {:error, :enoent} -> :ok
            {:error, reason} ->
              Logger.debug("[FileHistory] Could not purge #{backup_path}: #{inspect(reason)}")
          end
        end
      end)
    end)

    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec do_backup_file(state(), String.t(), String.t(), String.t()) ::
          {:ok, state()} | {:error, term()}
  defp do_backup_file(state, tracking_path, absolute_path, message_id) do
    dir = backup_dir(state)

    with :ok <- File.mkdir_p(dir) do
      version = next_version(state, tracking_path)
      hash = path_hash(tracking_path)
      backup_filename = "#{hash}@v#{version}"
      backup_path = Path.join(dir, backup_filename)

      {backup_file_name, backup_ok} =
        case File.copy(absolute_path, backup_path) do
          {:ok, _} ->
            # Restrict backup file to owner-read-only
            File.chmod(backup_path, 0o400)
            {backup_filename, true}

          {:error, :enoent} ->
            # File does not exist yet (new file case)
            {nil, true}

          {:error, reason} ->
            Logger.warning("[FileHistory] Failed to backup #{tracking_path}: #{inspect(reason)}")
            {nil, false}
        end

      if backup_ok do
        backup = %{
          backup_file_name: backup_file_name,
          version: version,
          backup_time: DateTime.utc_now()
        }

        updated_snapshots =
          update_latest_snapshot(state.snapshots, tracking_path, backup, message_id)

        updated_state = %{
          state
          | snapshots: updated_snapshots,
            tracked_files: MapSet.put(state.tracked_files, tracking_path)
        }

        {:ok, updated_state}
      else
        {:ok, state}
      end
    end
  end

  @spec restore_file(state(), String.t(), file_history_backup()) ::
          {:ok, String.t()} | {:error, term()}
  defp restore_file(state, tracking_path, backup) do
    absolute_path = expand_tracking_path(tracking_path, state.cwd)

    case backup.backup_file_name do
      nil ->
        # File did not exist; delete it
        case File.rm(absolute_path) do
          :ok -> {:ok, absolute_path}
          {:error, :enoent} -> {:ok, absolute_path}
          {:error, reason} -> {:error, {tracking_path, reason}}
        end

      filename ->
        backup_path = Path.join(backup_dir(state), filename)

        case File.copy(backup_path, absolute_path) do
          {:ok, _} -> {:ok, absolute_path}
          {:error, reason} -> {:error, {tracking_path, reason}}
        end
    end
  end

  @spec compute_file_diff(state(), String.t(), file_history_backup()) :: [map()]
  defp compute_file_diff(state, tracking_path, backup) do
    absolute_path = expand_tracking_path(tracking_path, state.cwd)

    backup_content =
      case backup.backup_file_name do
        nil -> ""
        filename ->
          case File.read(Path.join(backup_dir(state), filename)) do
            {:ok, content} -> content
            _ -> ""
          end
      end

    current_content =
      case File.read(absolute_path) do
        {:ok, content} -> content
        _ -> ""
      end

    if backup_content != current_content do
      backup_lines = String.split(backup_content, "\n")
      current_lines = String.split(current_content, "\n")

      insertions = length(current_lines) - length(backup_lines)
      deletions = max(0, length(backup_lines) - length(current_lines))
      extra_ins = max(0, insertions)

      [%{path: tracking_path, insertions: extra_ins, deletions: deletions}]
    else
      []
    end
  end

  @spec backup_dir(state()) :: String.t()
  defp backup_dir(state) do
    config_home =
      System.get_env("CLAUDE_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".claude")

    sanitized_cwd = state.cwd |> String.replace("/", "_") |> String.trim_leading("_")

    Path.join([config_home, "projects", sanitized_cwd, state.session_id, @backup_subdir])
  end

  @spec next_version(state(), String.t()) :: non_neg_integer()
  defp next_version(state, tracking_path) do
    state.snapshots
    |> Enum.flat_map(fn s ->
      case Map.get(s.tracked_file_backups, tracking_path) do
        nil -> []
        backup -> [backup.version]
      end
    end)
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  @spec path_hash(String.t()) :: String.t()
  defp path_hash(path) do
    :crypto.hash(:sha256, path)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  @spec maybe_shorten_path(String.t(), String.t()) :: String.t()
  defp maybe_shorten_path(file_path, cwd) do
    expanded = Path.expand(file_path)
    expanded_cwd = Path.expand(cwd)

    if String.starts_with?(expanded, expanded_cwd <> "/") do
      Path.relative_to(expanded, expanded_cwd)
    else
      expanded
    end
  end

  @spec expand_tracking_path(String.t(), String.t()) :: String.t()
  defp expand_tracking_path(tracking_path, cwd) do
    if Path.type(tracking_path) == :absolute do
      tracking_path
    else
      Path.join(cwd, tracking_path)
    end
  end

  @spec find_snapshot([file_history_snapshot()], String.t()) ::
          file_history_snapshot() | nil
  defp find_snapshot(snapshots, message_id) do
    Enum.find(snapshots, fn s -> s.message_id == message_id end)
  end

  @spec update_latest_snapshot(
          [file_history_snapshot()],
          String.t(),
          file_history_backup(),
          String.t()
        ) :: [file_history_snapshot()]
  defp update_latest_snapshot([], _path, backup, message_id) do
    [
      %{
        message_id: message_id,
        tracked_file_backups: %{},
        timestamp: backup.backup_time
      }
    ]
  end

  defp update_latest_snapshot(snapshots, tracking_path, backup, _message_id) do
    {head, [last]} = Enum.split(snapshots, length(snapshots) - 1)

    updated_last = %{
      last
      | tracked_file_backups: Map.put(last.tracked_file_backups, tracking_path, backup)
    }

    head ++ [updated_last]
  end

  @spec trim_snapshots([file_history_snapshot()]) :: [file_history_snapshot()]
  defp trim_snapshots(snapshots) when length(snapshots) > @max_snapshots do
    Enum.take(snapshots, -@max_snapshots)
  end

  defp trim_snapshots(snapshots), do: snapshots

  @spec env_truthy?(String.t()) :: boolean()
  defp env_truthy?(key) do
    System.get_env(key) in ["1", "true", "yes", "on"]
  end
end
