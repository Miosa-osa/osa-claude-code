defmodule ClaudeCode.Utils.Worktree do
  @moduledoc """
  Git worktree management: create, list, remove, and session lifecycle.

  Ported from: src/utils/worktree.ts (1,519 LOC)

  ## Overview

  Git worktrees allow multiple working directories to be checked out from
  a single repository simultaneously. This module wraps the standard
  `git worktree` subcommand and adds:

    * Slug validation to prevent path traversal
    * Symlink creation for large directories (`node_modules`) to avoid disk bloat
    * Session tracking via `WorktreeSession` structs
    * Cleanup registry integration so worktrees are removed on exit

  ## Directory Layout

  Worktrees are placed under `<canonical_git_root>/.claude/worktrees/<slug>`.

  ## Slug Rules

    * Max #{@max_slug_length} characters
    * Forward slashes allowed for nesting (each segment validated separately)
    * Each segment: only letters, digits, dots, underscores, dashes
    * No `.` or `..` segments
  """

  require Logger

  alias ClaudeCode.Utils.Git

  @max_slug_length 64
  @valid_segment_re ~r/^[a-zA-Z0-9._-]+$/
  @worktrees_subdir Path.join([".claude", "worktrees"])

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type worktree_session :: %{
          original_cwd: String.t(),
          worktree_path: String.t(),
          worktree_name: String.t(),
          worktree_branch: String.t() | nil,
          original_branch: String.t() | nil,
          original_head_commit: String.t() | nil,
          session_id: String.t(),
          tmux_session_name: String.t() | nil,
          hook_based: boolean(),
          creation_time_ms: non_neg_integer() | nil
        }

  @type create_opts :: %{
          optional(:branch) => String.t(),
          optional(:base_ref) => String.t(),
          optional(:symlink_dirs) => [String.t()],
          optional(:copy_settings) => boolean()
        }

  @type worktree_info :: %{
          path: String.t(),
          head: String.t(),
          branch: String.t() | nil,
          is_main: boolean(),
          is_bare: boolean(),
          is_detached: boolean()
        }

  # ---------------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------------

  @doc """
  Validate a worktree slug to prevent path traversal and injection.

  Raises `ArgumentError` if the slug is invalid. Designed to be called
  before any side effects (git commands, symlinks, chdir).
  """
  @spec validate_slug!(String.t()) :: :ok
  def validate_slug!(slug) when is_binary(slug) do
    if String.length(slug) > @max_slug_length do
      raise ArgumentError,
            "Invalid worktree name: must be #{@max_slug_length} characters or fewer (got #{String.length(slug)})"
    end

    for segment <- String.split(slug, "/") do
      if segment in [".", ".."] do
        raise ArgumentError,
              ~s|Invalid worktree name "#{slug}": must not contain "." or ".." path segments|
      end

      unless Regex.match?(@valid_segment_re, segment) do
        raise ArgumentError,
              ~s|Invalid worktree name "#{slug}": each "/"-separated segment must be non-empty| <>
                " and contain only letters, digits, dots, underscores, and dashes"
      end
    end

    :ok
  end

  @doc """
  Return `{:ok, :valid}` or `{:error, reason}` without raising.
  """
  @spec validate_slug(String.t()) :: {:ok, :valid} | {:error, String.t()}
  def validate_slug(slug) do
    validate_slug!(slug)
    {:ok, :valid}
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  # ---------------------------------------------------------------------------
  # Core operations
  # ---------------------------------------------------------------------------

  @doc """
  Create a new worktree for `slug` under `<canonical_root>/.claude/worktrees/`.

  Options:
    * `:branch`       — branch name to create/checkout (defaults to slug with `/` → `-`)
    * `:base_ref`     — base commit/branch for the new branch (defaults to current HEAD)
    * `:symlink_dirs` — list of directory names to symlink from the main repo (e.g. `["node_modules"]`)
    * `:copy_settings` — copy `.claude/settings.json` into the worktree (default false)

  Returns `{:ok, worktree_session}` on success.
  """
  @spec create(String.t(), String.t(), create_opts()) ::
          {:ok, worktree_session()} | {:error, term()}
  def create(cwd, slug, opts \\ %{}) do
    with :ok <- validate_slug!(slug),
         {:ok, canonical_root} <- find_canonical_root(cwd),
         {:ok, original_branch} <- Git.get_branch(cwd),
         {:ok, original_head} <- Git.get_head_sha(cwd) do
      worktree_path = Path.join([canonical_root, @worktrees_subdir, slug])
      branch = Map.get(opts, :branch, slug_to_branch(slug))
      base_ref = Map.get(opts, :base_ref, "HEAD")

      start_ms = System.monotonic_time(:millisecond)

      with :ok <- File.mkdir_p(Path.dirname(worktree_path)),
           :ok <- git_worktree_add(worktree_path, branch, base_ref, cwd),
           :ok <- maybe_symlink_dirs(canonical_root, worktree_path, Map.get(opts, :symlink_dirs, [])),
           :ok <- maybe_copy_settings(canonical_root, worktree_path, Map.get(opts, :copy_settings, false)) do
        creation_time_ms = System.monotonic_time(:millisecond) - start_ms

        session = %{
          original_cwd: cwd,
          worktree_path: worktree_path,
          worktree_name: slug,
          worktree_branch: branch,
          original_branch: original_branch,
          original_head_commit: original_head,
          session_id: generate_session_id(),
          tmux_session_name: nil,
          hook_based: false,
          creation_time_ms: creation_time_ms
        }

        Logger.debug("[Worktree] Created worktree at #{worktree_path} in #{creation_time_ms}ms")
        {:ok, session}
      end
    end
  rescue
    e in ArgumentError -> {:error, {:invalid_slug, Exception.message(e)}}
  end

  @doc """
  List all worktrees for the repository containing `cwd`.

  Returns `{:ok, [worktree_info()]}` with the main worktree listed first.
  """
  @spec list(String.t()) :: {:ok, [worktree_info()]} | {:error, term()}
  def list(cwd \\ ".") do
    case Git.run_git(["worktree", "list", "--porcelain"], cwd: cwd) do
      {:ok, output} -> {:ok, parse_worktree_list(output)}
      error -> error
    end
  end

  @doc """
  Remove the worktree at `worktree_path`.

  Options:
    * `:force` — pass `--force` to git (default false)
    * `:delete_branch` — delete the worktree's branch after removal (default false)
  """
  @spec remove(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def remove(worktree_path, cwd \\ ".", opts \\ []) do
    args =
      if Keyword.get(opts, :force, false) do
        ["worktree", "remove", "--force", worktree_path]
      else
        ["worktree", "remove", worktree_path]
      end

    with :ok <-
           (case Git.run_git(args, cwd: cwd) do
              {:ok, _} -> :ok
              error -> error
            end) do
      if Keyword.get(opts, :delete_branch, false) do
        case worktree_branch(worktree_path) do
          {:ok, branch} ->
            case Git.run_git(["branch", "-d", branch], cwd: cwd) do
              {:ok, _} -> :ok
              # Branch may not be fully merged; ignore
              {:error, _} -> :ok
            end

          {:error, _} ->
            :ok
        end
      else
        :ok
      end
    end
  end

  @doc """
  Remove all worktrees under `<canonical_root>/.claude/worktrees/`.

  Silently ignores errors for individual worktrees. Returns the count of
  successfully removed worktrees.
  """
  @spec cleanup_all(String.t()) :: {:ok, non_neg_integer()}
  def cleanup_all(cwd \\ ".") do
    case find_canonical_root(cwd) do
      {:error, _} ->
        {:ok, 0}

      {:ok, root} ->
        worktrees_dir = Path.join(root, @worktrees_subdir)

        removed =
          case File.ls(worktrees_dir) do
            {:error, _} ->
              0

            {:ok, entries} ->
              entries
              |> Enum.filter(fn name -> File.dir?(Path.join(worktrees_dir, name)) end)
              |> Enum.reduce(0, fn name, count ->
                path = Path.join(worktrees_dir, name)

                case remove(path, cwd, force: true) do
                  :ok -> count + 1
                  {:error, reason} ->
                    Logger.warning("[Worktree] Failed to remove #{path}: #{inspect(reason)}")
                    count
                end
              end)
          end

        {:ok, removed}
    end
  end

  @doc """
  Return the session struct for an existing worktree session, given the path.

  Reads the branch and HEAD from the worktree on disk.
  """
  @spec resume(String.t(), String.t()) ::
          {:ok, worktree_session()} | {:error, :not_found}
  def resume(worktree_path, cwd) do
    if File.dir?(worktree_path) do
      branch =
        case Git.get_branch(worktree_path) do
          {:ok, b} -> b
          _ -> nil
        end

      session = %{
        original_cwd: cwd,
        worktree_path: worktree_path,
        worktree_name: Path.basename(worktree_path),
        worktree_branch: branch,
        original_branch: nil,
        original_head_commit: nil,
        session_id: generate_session_id(),
        tmux_session_name: nil,
        hook_based: false,
        creation_time_ms: nil
      }

      {:ok, session}
    else
      {:error, :not_found}
    end
  end

  @doc """
  Resolve the worktrees directory path for the canonical root of `cwd`.
  """
  @spec worktrees_dir(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def worktrees_dir(cwd \\ ".") do
    case find_canonical_root(cwd) do
      {:ok, root} -> {:ok, Path.join(root, @worktrees_subdir)}
      error -> error
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec find_canonical_root(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp find_canonical_root(cwd) do
    case Git.find_canonical_git_root(cwd) do
      {:ok, root} -> {:ok, root}
      {:error, :not_found} -> {:error, {:not_a_git_repo, cwd}}
    end
  end

  @spec git_worktree_add(String.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  defp git_worktree_add(path, branch, base_ref, cwd) do
    # Try to create the branch first; if it already exists just check it out.
    args = ["worktree", "add", "-b", branch, path, base_ref]

    case Git.run_git(args, cwd: cwd) do
      {:ok, _} ->
        :ok

      {:error, _} ->
        # Branch may already exist; try without -b
        case Git.run_git(["worktree", "add", path, branch], cwd: cwd) do
          {:ok, _} -> :ok
          error -> error
        end
    end
  end

  @spec maybe_symlink_dirs(String.t(), String.t(), [String.t()]) :: :ok
  defp maybe_symlink_dirs(_repo_root, _worktree_path, []), do: :ok

  defp maybe_symlink_dirs(repo_root, worktree_path, dirs) do
    Enum.each(dirs, fn dir ->
      # Validate dir name (no path traversal)
      if String.contains?(dir, "..") or String.starts_with?(dir, "/") do
        Logger.warning("[Worktree] Skipping symlink for #{dir}: path traversal detected")
      else
        source = Path.join(repo_root, dir)
        dest = Path.join(worktree_path, dir)

        unless File.exists?(dest) do
          case File.ln_s(source, dest) do
            :ok ->
              Logger.debug("[Worktree] Symlinked #{dir} from main repo to worktree")

            {:error, :enoent} ->
              # Source does not exist yet — skip silently
              :ok

            {:error, reason} ->
              Logger.warning("[Worktree] Failed to symlink #{dir}: #{inspect(reason)}")
          end
        end
      end
    end)

    :ok
  end

  @spec maybe_copy_settings(String.t(), String.t(), boolean()) :: :ok
  defp maybe_copy_settings(_repo_root, _worktree_path, false), do: :ok

  defp maybe_copy_settings(repo_root, worktree_path, true) do
    src = Path.join([repo_root, ".claude", "settings.json"])
    dst_dir = Path.join(worktree_path, ".claude")
    dst = Path.join(dst_dir, "settings.json")

    if File.exists?(src) do
      with :ok <- File.mkdir_p(dst_dir),
           {:ok, _} <- File.copy(src, dst) do
        :ok
      else
        _ -> :ok
      end
    else
      :ok
    end
  end

  @spec parse_worktree_list(String.t()) :: [worktree_info()]
  defp parse_worktree_list(output) do
    # Porcelain output blocks are separated by blank lines.
    output
    |> String.split("\n\n", trim: true)
    |> Enum.map(&parse_worktree_block/1)
    |> Enum.reject(&is_nil/1)
  end

  @spec parse_worktree_block(String.t()) :: worktree_info() | nil
  defp parse_worktree_block(block) do
    lines = String.split(block, "\n", trim: true)

    attrs =
      Enum.reduce(lines, %{}, fn line, acc ->
        case String.split(line, " ", parts: 2) do
          [key, value] -> Map.put(acc, key, value)
          [key] -> Map.put(acc, key, true)
          _ -> acc
        end
      end)

    path = Map.get(attrs, "worktree")

    if is_nil(path) do
      nil
    else
      branch_raw = Map.get(attrs, "branch")

      branch =
        if is_binary(branch_raw) do
          String.replace_prefix(branch_raw, "refs/heads/", "")
        else
          nil
        end

      %{
        path: path,
        head: Map.get(attrs, "HEAD", ""),
        branch: branch,
        is_main: Map.has_key?(attrs, "bare") == false and branch != nil,
        is_bare: Map.has_key?(attrs, "bare"),
        is_detached: Map.has_key?(attrs, "detached")
      }
    end
  end

  @spec worktree_branch(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp worktree_branch(worktree_path) do
    Git.get_branch(worktree_path)
  end

  @spec slug_to_branch(String.t()) :: String.t()
  defp slug_to_branch(slug) do
    String.replace(slug, "/", "-")
  end

  @spec generate_session_id() :: String.t()
  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
