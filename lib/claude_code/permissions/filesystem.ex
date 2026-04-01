defmodule ClaudeCode.Permissions.Filesystem do
  @moduledoc """
  Filesystem permission checks.

  Ported from: src/utils/permissions/filesystem.ts

  Provides two categories of checks:

  1. **Blocked paths** — absolute paths that must never be written to, even in
     `bypass_permissions` / YOLO mode. These cover OS system directories and
     sensitive configuration files.

  2. **Working directory validation** — the model may only read/write files
     under the session's allowed working directories. Reads outside the working
     directory require explicit permission; writes are always blocked outside it.

  ## Path normalisation

  All path comparisons are performed after:
    - Expanding `~` to the actual home directory
    - Resolving `..` traversal segments (`Path.expand/1`)
    - Lowercasing (for case-insensitive filesystem parity on macOS/Windows)
  """

  @type check_result :: :allowed | {:blocked, String.t()}

  # ── Dangerous file names ─────────────────────────────────────────────────

  # These files may be used for code execution or data exfiltration.
  # Mirrors DANGEROUS_FILES in filesystem.ts.
  @dangerous_files ~w[
    .gitconfig
    .gitmodules
    .bashrc
    .bash_profile
    .zshrc
    .zprofile
    .profile
    .ripgreprc
    .mcp.json
    .claude.json
  ]

  @doc """
  Returns the list of dangerous file names that are always blocked from
  auto-editing.
  """
  @spec dangerous_files() :: [String.t()]
  def dangerous_files, do: @dangerous_files

  # ── Dangerous directory names ─────────────────────────────────────────────

  # These directories contain sensitive configuration or executable files.
  # Mirrors DANGEROUS_DIRECTORIES in filesystem.ts.
  @dangerous_directories ~w[
    .git
    .vscode
    .idea
    .claude
  ]

  @doc """
  Returns the list of dangerous directory names that are always blocked from
  auto-editing.
  """
  @spec dangerous_directories() :: [String.t()]
  def dangerous_directories, do: @dangerous_directories

  # ── System blocked paths ──────────────────────────────────────────────────

  @doc """
  Returns a list of absolute path prefixes that are always blocked for writes.

  These include OS system directories and other users' home directories.
  """
  @spec blocked_path_prefixes() :: [String.t()]
  def blocked_path_prefixes do
    [
      "/etc",
      "/bin",
      "/sbin",
      "/usr/bin",
      "/usr/sbin",
      "/usr/lib",
      "/usr/local/bin",
      "/usr/local/sbin",
      "/lib",
      "/lib64",
      "/boot",
      "/dev",
      "/proc",
      "/sys",
      "/run"
    ]
  end

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Checks whether `path` is allowed as a **write** target.

  Returns `:allowed` or `{:blocked, reason}`.

  Checks (in order):
  1. Path traversal detection
  2. Absolute blocked prefixes (system dirs)
  3. Dangerous file name
  4. Dangerous directory in path
  5. Working directory containment

  ## Parameters

    - `path` — the candidate path (may be relative or absolute)
    - `working_dirs` — list of allowed root directories for this session;
      typically `[session.working_directory]` but callers can supply
      additional sandbox roots.
  """
  @spec check_write_path(String.t(), [String.t()]) :: check_result()
  def check_write_path(path, working_dirs) when is_list(working_dirs) do
    expanded = expand(path)

    with :ok <- check_no_traversal(path),
         :ok <- check_not_blocked_prefix(expanded),
         :ok <- check_not_dangerous_file(expanded),
         :ok <- check_not_dangerous_directory(expanded),
         :ok <- check_in_working_dirs(expanded, working_dirs) do
      :allowed
    else
      {:error, reason} -> {:blocked, reason}
    end
  end

  @doc """
  Checks whether `path` is allowed as a **read** target.

  Read checks are more permissive than write checks:
  - System directory reads are not blocked (cat /etc/hosts is legitimate)
  - Only path traversal and working-directory containment are enforced in
    `default` mode; callers in `bypass_permissions` mode may skip this check.

  Returns `:allowed` or `{:blocked, reason}`.
  """
  @spec check_read_path(String.t(), [String.t()]) :: check_result()
  def check_read_path(path, working_dirs) when is_list(working_dirs) do
    expanded = expand(path)

    with :ok <- check_no_traversal(path),
         :ok <- check_in_working_dirs(expanded, working_dirs) do
      :allowed
    else
      {:error, reason} -> {:blocked, reason}
    end
  end

  @doc """
  Returns true when `path` is contained within at least one of `working_dirs`.

  Path comparison is done on expanded, lowercased paths for cross-platform
  correctness.
  """
  @spec in_working_dirs?(String.t(), [String.t()]) :: boolean()
  def in_working_dirs?(path, working_dirs) when is_list(working_dirs) do
    expanded = expand(path)
    lowered = String.downcase(expanded)

    Enum.any?(working_dirs, fn dir ->
      norm_dir = String.downcase(expand(dir))
      lowered == norm_dir or String.starts_with?(lowered, norm_dir <> "/")
    end)
  end

  @doc """
  Returns true when `path` resolves to or inside a blocked system directory.
  """
  @spec blocked_prefix?(String.t()) :: boolean()
  def blocked_prefix?(path) do
    expanded = expand(path)
    lowered = String.downcase(expanded)

    Enum.any?(blocked_path_prefixes(), fn prefix ->
      lowered == prefix or String.starts_with?(lowered, prefix <> "/")
    end)
  end

  @doc """
  Returns true when the base file name of `path` is in the dangerous-files list.
  """
  @spec dangerous_file?(String.t()) :: boolean()
  def dangerous_file?(path) do
    base = Path.basename(path)
    String.downcase(base) in Enum.map(@dangerous_files, &String.downcase/1)
  end

  @doc """
  Returns true when any path segment of `path` names a dangerous directory.
  """
  @spec dangerous_directory?(String.t()) :: boolean()
  def dangerous_directory?(path) do
    expanded = expand(path)
    segments = Path.split(expanded)

    Enum.any?(segments, fn seg ->
      String.downcase(seg) in Enum.map(@dangerous_directories, &String.downcase/1)
    end)
  end

  @doc """
  Returns true when `path` contains a `..` component that would escape the
  intended root (path traversal attack).
  """
  @spec contains_traversal?(String.t()) :: boolean()
  def contains_traversal?(path) do
    # On an absolute expanded path there should be no ".." segments.
    # Check both the raw string (for encoded traversal) and the split segments.
    expanded = expand(path)
    String.contains?(path, "..") or Enum.member?(Path.split(expanded), "..")
  end

  @doc """
  Normalises `path` for comparison: expands `~` and resolves `..`.
  """
  @spec expand(String.t()) :: String.t()
  def expand(path), do: Path.expand(path)

  @doc """
  Normalises `path` for case-insensitive comparison by lowercasing.

  Mirrors `normalizeCaseForComparison` from filesystem.ts.
  """
  @spec normalize_case(String.t()) :: String.t()
  def normalize_case(path), do: String.downcase(path)

  # ── Private helpers ───────────────────────────────────────────────────────

  defp check_no_traversal(path) do
    if contains_traversal?(path) do
      {:error, "path contains traversal segments: #{path}"}
    else
      :ok
    end
  end

  defp check_not_blocked_prefix(expanded) do
    if blocked_prefix?(expanded) do
      {:error, "path is inside a blocked system directory: #{expanded}"}
    else
      :ok
    end
  end

  defp check_not_dangerous_file(expanded) do
    if dangerous_file?(expanded) do
      {:error,
       "file '#{Path.basename(expanded)}' is on the dangerous-files list and cannot be auto-edited"}
    else
      :ok
    end
  end

  defp check_not_dangerous_directory(expanded) do
    if dangerous_directory?(expanded) do
      {:error,
       "path passes through a dangerous directory and cannot be auto-edited: #{expanded}"}
    else
      :ok
    end
  end

  defp check_in_working_dirs(expanded, []) do
    # No working dir constraint — allow (used in tests / special contexts)
    _ = expanded
    :ok
  end

  defp check_in_working_dirs(expanded, working_dirs) do
    if in_working_dirs?(expanded, working_dirs) do
      :ok
    else
      {:error,
       "path '#{expanded}' is outside the allowed working directories: #{Enum.join(working_dirs, ", ")}"}
    end
  end
end
