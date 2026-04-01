defmodule ClaudeCode.Utils.FsOperations do
  @moduledoc """
  Filesystem operation helpers and path resolution utilities.

  Ported from: src/utils/fsOperations.ts

  ## Overview

  Provides `safe_resolve_path/1` for canonicalising file paths while handling
  symlinks, FIFOs, sockets, and other edge cases gracefully, and
  `is_duplicate_path/2` for deduplication across a visited-path set.

  These functions mirror the behaviour of the TypeScript `safeResolvePath` and
  `isDuplicatePath` helpers that gate file-edit and file-read tools.

  ## Key Functions

    * `safe_resolve_path/1` — Resolve symlinks without blocking on FIFOs/sockets.
    * `is_duplicate_path/2` — Check and record whether a path has already been visited.
    * `path_exists?/1` — Non-throwing existence check.
    * `read_file_safe/1` — Non-throwing `File.read/1` wrapper returning `nil` on error.
    * `get_file_modification_time/1` — Floored mtime in milliseconds.
    * `is_dir_empty?/1` — Returns true for empty or non-existent directories.
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Safely resolves `file_path` to its canonical form by following symlinks.

  Returns `%{resolved_path: String.t(), is_symlink: boolean(), is_canonical: boolean()}`.

  Special-case paths (UNC, FIFOs, sockets, character/block devices) are
  returned as-is with `is_symlink: false, is_canonical: false`.

  When lstat or realpath fails for any reason, the original path is returned
  so that the caller can continue (e.g. creating a new file at that path).
  """
  @spec safe_resolve_path(String.t()) :: %{
          resolved_path: String.t(),
          is_symlink: boolean(),
          is_canonical: boolean()
        }
  def safe_resolve_path(file_path) when is_binary(file_path) do
    # Block UNC paths to avoid network requests on Windows.
    if String.starts_with?(file_path, "//") or String.starts_with?(file_path, "\\\\") do
      %{resolved_path: file_path, is_symlink: false, is_canonical: false}
    else
      resolve_with_realpath(file_path)
    end
  end

  @doc """
  Returns `true` when `path` has already been recorded in `visited` (a
  `MapSet`), after resolving symlinks.

  The resolved path is added to `visited` when it is NOT a duplicate.
  Because `MapSet` is immutable, this function returns `{is_duplicate, updated_visited}`.

  ## Examples

      iex> visited = MapSet.new()
      iex> {dup, v2} = ClaudeCode.Utils.FsOperations.is_duplicate_path("/tmp/foo", visited)
      iex> dup
      false
      iex> {dup2, _v3} = ClaudeCode.Utils.FsOperations.is_duplicate_path("/tmp/foo", v2)
      iex> dup2
      true
  """
  @spec is_duplicate_path(String.t(), MapSet.t()) :: {boolean(), MapSet.t()}
  def is_duplicate_path(file_path, visited) when is_binary(file_path) do
    %{resolved_path: resolved} = safe_resolve_path(file_path)

    if MapSet.member?(visited, resolved) do
      {true, visited}
    else
      {false, MapSet.put(visited, resolved)}
    end
  end

  @doc """
  Returns `true` when `path` exists on the filesystem (file, directory, or
  any other node).  Does not raise on error.
  """
  @spec path_exists?(String.t()) :: boolean()
  def path_exists?(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Reads `filepath` as a UTF-8 string, returning `nil` on any error.
  """
  @spec read_file_safe(String.t()) :: String.t() | nil
  def read_file_safe(filepath) when is_binary(filepath) do
    case File.read(filepath) do
      {:ok, content} -> content
      {:error, _} -> nil
    end
  end

  @doc """
  Returns the floor of the file's modification time in milliseconds since
  the Unix epoch, or `nil` if the file cannot be stat'd.

  The floor eliminates sub-millisecond precision differences that arise from
  file-system rounding and IDE watchers touching files without changing content.
  """
  @spec get_file_modification_time(String.t()) :: non_neg_integer() | nil
  def get_file_modification_time(file_path) when is_binary(file_path) do
    case File.stat(file_path, time: :posix) do
      {:ok, %{mtime: mtime}} ->
        # mtime is in seconds (posix); convert to ms and floor.
        floor(mtime * 1_000)

      {:error, _} ->
        nil
    end
  end

  @doc """
  Returns `true` when `dir_path` is an empty directory or does not exist.
  Returns `false` for non-empty directories or on unexpected errors (e.g.
  permission denied on macOS protected folders).
  """
  @spec is_dir_empty?(String.t()) :: boolean()
  def is_dir_empty?(dir_path) when is_binary(dir_path) do
    case File.ls(dir_path) do
      {:ok, []} -> true
      {:ok, _} -> false
      # ENOENT: directory doesn't exist → treat as empty
      {:error, :enoent} -> true
      # Any other error: assume not empty
      {:error, _} -> false
    end
  end

  @doc """
  Writes `content` atomically to `file_path` using a temp file and rename.

  Preserves existing file permissions when overwriting.  Falls back to a
  direct write if the atomic rename fails.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec write_file_atomic(String.t(), binary(), keyword()) ::
          :ok | {:error, term()}
  def write_file_atomic(file_path, content, opts \\ []) when is_binary(file_path) do
    encoding = Keyword.get(opts, :encoding, :utf8)
    tmp_path = "#{file_path}.tmp.#{System.pid()}.#{System.monotonic_time()}"

    # Preserve existing permissions
    mode =
      case File.stat(file_path) do
        {:ok, %{mode: m}} -> m
        _ -> nil
      end

    write_result =
      if encoding == :utf8 do
        File.write(tmp_path, content)
      else
        File.write(tmp_path, content, [:binary])
      end

    with :ok <- write_result,
         :ok <- maybe_chmod(tmp_path, mode),
         :ok <- File.rename(tmp_path, file_path) do
      :ok
    else
      error ->
        # Clean up temp file on error, then fall back
        File.rm(tmp_path)
        # Fallback: direct write
        if encoding == :utf8 do
          File.write(file_path, content)
        else
          File.write(file_path, content, [:binary])
        end
        |> case do
          :ok -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Returns the path to the user's Desktop directory.

  Falls back to the home directory when the Desktop folder does not exist.
  Handles WSL Windows Desktop paths when `USERPROFILE` is set.
  """
  @spec get_desktop_path() :: String.t()
  def get_desktop_path do
    home = System.user_home!()
    platform = detect_platform()

    case platform do
      :windows ->
        windows_desktop(home)

      _ ->
        desktop = Path.join(home, "Desktop")

        if File.dir?(desktop) do
          desktop
        else
          home
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec resolve_with_realpath(String.t()) :: %{
          resolved_path: String.t(),
          is_symlink: boolean(),
          is_canonical: boolean()
        }
  defp resolve_with_realpath(file_path) do
    case :file.read_link_info(file_path) do
      {:ok, fileinfo} ->
        type = elem(fileinfo, 2)

        if type in [:device, :other] do
          # FIFOs, sockets, character devices, block devices — skip
          %{resolved_path: file_path, is_symlink: false, is_canonical: false}
        else
          # Try to resolve the realpath
          case :file.read_link_all(file_path) do
            {:ok, _} ->
              # It IS a symlink — get realpath
              case :file.read_link(file_path) do
                {:ok, link_target} ->
                  resolved =
                    if Path.type(link_target) == :absolute do
                      link_target
                    else
                      Path.join(Path.dirname(file_path), link_target) |> Path.expand()
                    end

                  %{resolved_path: resolved, is_symlink: true, is_canonical: false}

                {:error, _} ->
                  %{resolved_path: file_path, is_symlink: false, is_canonical: false}
              end

            {:error, _} ->
              # Not a symlink — path itself is canonical
              %{resolved_path: file_path, is_symlink: false, is_canonical: true}
          end
        end

      {:error, _} ->
        # lstat failed — return original (allows creating new files)
        %{resolved_path: file_path, is_symlink: false, is_canonical: false}
    end
  end

  @spec maybe_chmod(String.t(), non_neg_integer() | nil) :: :ok | {:error, term()}
  defp maybe_chmod(_path, nil), do: :ok

  defp maybe_chmod(path, mode) do
    case File.chmod(path, mode) do
      :ok -> :ok
      # Non-fatal — proceed anyway
      {:error, _} -> :ok
    end
  end

  @spec detect_platform() :: :windows | :macos | :linux
  defp detect_platform do
    case :os.type() do
      {:win32, _} -> :windows
      {:unix, :darwin} -> :macos
      _ -> :linux
    end
  end

  @spec windows_desktop(String.t()) :: String.t()
  defp windows_desktop(home) do
    case System.get_env("USERPROFILE") do
      nil ->
        Path.join(home, "Desktop")

      userprofile ->
        wsl = String.replace(userprofile, ~r/^[A-Z]:/, "")
        desktop = "/mnt/c#{wsl}/Desktop"

        if File.dir?(desktop) do
          desktop
        else
          Path.join(home, "Desktop")
        end
    end
  end
end
