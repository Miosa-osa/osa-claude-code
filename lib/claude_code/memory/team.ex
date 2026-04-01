defmodule ClaudeCode.Memory.Team do
  @moduledoc """
  Team shared memory — paths, validation, and sync utilities.

  Ported from: src/memdir/teamMemPaths.ts

  Team memory lives as a subdirectory of the auto-memory directory, scoped
  per-project.  All path validation includes symlink resolution to prevent
  traversal attacks (PSR M22186).

  Security model:
  - `validate_team_mem_write_path/2` resolves symlinks on the deepest existing
    ancestor before checking containment — a symlink pointing outside `team/`
    is caught even if the string-level check would pass.
  - Null bytes, URL-encoded traversals, and Unicode normalization attacks are
    rejected in `sanitize_path_key/1`.
  - Absolute path keys are rejected (they bypass the join).
  """

  alias ClaudeCode.Memory.Memdir

  # ── Path helpers ──────────────────────────────────────────────────────────────

  @doc """
  Returns the team memory directory path:
  `<auto_mem_path>/team/`
  """
  @spec team_mem_path(String.t()) :: String.t()
  def team_mem_path(project_root) do
    path = Path.join(Memdir.auto_mem_path(project_root), "team")
    String.trim_trailing(path, "/") <> "/"
  end

  @doc """
  Returns the team MEMORY.md entrypoint path:
  `<auto_mem_path>/team/MEMORY.md`
  """
  @spec team_mem_entrypoint(String.t()) :: String.t()
  def team_mem_entrypoint(project_root) do
    Path.join([Memdir.auto_mem_path(project_root), "team", "MEMORY.md"])
  end

  @doc """
  Returns true when `file_path` is within the team memory directory and team
  memory is enabled.
  """
  @spec team_mem_file?(String.t(), String.t()) :: boolean()
  def team_mem_file?(project_root, file_path) do
    team_memory_enabled?() and team_mem_path?(project_root, file_path)
  end

  @doc """
  Returns true when a resolved absolute path is within the team memory
  directory.  Uses `Path.expand/1` to normalize `..` segments — does NOT
  resolve symlinks (use `validate_team_mem_write_path/2` for that).
  """
  @spec team_mem_path?(String.t(), String.t()) :: boolean()
  def team_mem_path?(project_root, file_path) do
    resolved = Path.expand(file_path)
    team_dir = team_mem_path(project_root)
    String.starts_with?(resolved, team_dir)
  end

  @doc """
  Whether team memory features are enabled.

  Team memory requires auto memory to be enabled.  Controlled by the
  `CLAUDE_CODE_TEAM_MEMORY` env var (`1`/`true` to enable).
  """
  @spec team_memory_enabled?() :: boolean()
  def team_memory_enabled? do
    System.get_env("CLAUDE_CODE_TEAM_MEMORY") in ["1", "true"]
  end

  # ── Path validation ───────────────────────────────────────────────────────────

  @doc """
  Sanitize a relative path key from an external source.

  Returns `{:ok, key}` or `{:error, reason}` for:
  - Null bytes (can truncate paths in C-based syscalls)
  - URL-encoded traversals (e.g. `%2e%2e%2f` = `../`)
  - Unicode normalization attacks (fullwidth `．．／` → `../` under NFKC)
  - Backslashes (Windows path separator used as traversal vector)
  - Absolute paths (bypass the join entirely)
  """
  @spec sanitize_path_key(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def sanitize_path_key(key) do
    cond do
      String.contains?(key, "\0") ->
        {:error, "null byte in path key: #{inspect(key)}"}

      String.starts_with?(key, "/") ->
        {:error, "absolute path key: #{inspect(key)}"}

      String.contains?(key, "\\") ->
        {:error, "backslash in path key: #{inspect(key)}"}

      url_encoded_traversal?(key) ->
        {:error, "URL-encoded traversal in path key: #{inspect(key)}"}

      unicode_normalization_traversal?(key) ->
        {:error, "unicode-normalized traversal in path key: #{inspect(key)}"}

      true ->
        {:ok, key}
    end
  end

  @doc """
  Validate a write path against the team memory directory.

  Returns `{:ok, resolved_path}` or `{:error, reason}`.

  Two-pass check:
  1. `Path.expand/1` to normalize `..` segments and check string containment.
  2. Symlink-resolution of the deepest existing ancestor via `:file.read_link_info/1`.
  """
  @spec validate_team_mem_write_path(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def validate_team_mem_write_path(project_root, file_path) do
    if String.contains?(file_path, "\0") do
      {:error, "null byte in path: #{inspect(file_path)}"}
    else
      resolved = Path.expand(file_path)
      team_dir = team_mem_path(project_root)

      if not String.starts_with?(resolved, team_dir) do
        {:error, "path escapes team memory directory: #{inspect(file_path)}"}
      else
        # Second pass: check real (symlink-resolved) path.
        case realpath_deepest_existing(resolved) do
          {:ok, real_path} ->
            case real_team_dir(team_dir) do
              {:ok, real_team} ->
                if real_path == real_team or String.starts_with?(real_path, real_team <> "/") do
                  {:ok, resolved}
                else
                  {:error, "path escapes team memory directory via symlink: #{inspect(file_path)}"}
                end

              # Team dir doesn't exist yet — symlink escape impossible.
              {:error, :enoent} ->
                {:ok, resolved}

              {:error, _reason} ->
                {:error, "cannot verify path containment: #{inspect(file_path)}"}
            end

          {:error, reason} ->
            {:error, "path traversal detected: #{reason}"}
        end
      end
    end
  end

  @doc """
  Validate a relative path key against the team memory directory.

  Sanitizes the key, joins with team dir, then calls
  `validate_team_mem_write_path/2`.
  """
  @spec validate_team_mem_key(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def validate_team_mem_key(project_root, relative_key) do
    with {:ok, _} <- sanitize_path_key(relative_key) do
      team_dir = team_mem_path(project_root)
      full_path = Path.join(team_dir, relative_key)
      validate_team_mem_write_path(project_root, full_path)
    end
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp url_encoded_traversal?(key) do
    try do
      decoded = URI.decode(key)

      decoded != key and
        (String.contains?(decoded, "..") or String.contains?(decoded, "/"))
    rescue
      _ -> false
    end
  end

  defp unicode_normalization_traversal?(key) do
    normalized = :unicode.characters_to_nfd_binary(key)

    is_binary(normalized) and
      normalized != key and
      (String.contains?(normalized, "..") or
         String.contains?(normalized, "/") or
         String.contains?(normalized, "\\") or
         String.contains?(normalized, "\0"))
  end

  # Resolve symlinks on the deepest existing ancestor.
  # The target file may not exist yet; walk up until File.real_path succeeds.
  defp realpath_deepest_existing(absolute_path) do
    realpath_walk(absolute_path, [])
  end

  defp realpath_walk(path, tail) do
    parent = Path.dirname(path)

    if parent == path do
      # Reached filesystem root.
      {:ok, path}
    else
      case :file.read_link_info(String.to_charlist(path)) do
        {:ok, info} ->
          if info.type == :symlink do
            # Dangling symlink: the link itself exists but the target doesn't.
            {:error, "dangling symlink detected: #{path}"}
          else
            case File.real_path(path) do
              {:ok, real} ->
                result = if tail == [], do: real, else: Path.join([real | Enum.reverse(tail)])
                {:ok, result}

              {:error, :enoent} ->
                # Walk up.
                segment = Path.basename(path)
                realpath_walk(parent, [segment | tail])

              {:error, reason} ->
                {:error, "#{inspect(reason)}: #{path}"}
            end
          end

        {:error, :enoent} ->
          # Truly non-existent: walk up.
          segment = Path.basename(path)
          realpath_walk(parent, [segment | tail])

        {:error, reason} ->
          {:error, "#{inspect(reason)}: #{path}"}
      end
    end
  end

  defp real_team_dir(team_dir) do
    canonical = String.trim_trailing(team_dir, "/")
    File.real_path(canonical)
  end
end
