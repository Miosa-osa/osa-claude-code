defmodule ClaudeCode.Utils.Git.GitFilesystem do
  @moduledoc """
  Filesystem-based git state reading — avoids spawning git subprocesses.

  Ported from: src/utils/git/gitFilesystem.ts

  Covers:

    * Resolving `.git` directories (including worktrees / submodules)
    * Parsing `HEAD` (branch name or detached SHA)
    * Resolving refs via loose files and `packed-refs`
    * Caching HEAD / branch / remote URL / default branch
    * Shallow-clone detection
    * Worktree count from the filesystem

  ## Security

  All branch names and SHAs read from `.git/` are validated before use.
  `isSafeRefName/1` rejects path traversal (`..`), leading `-`, shell
  metacharacters, and non-ASCII. `isValidGitSha/1` accepts only full 40-hex
  (SHA-1) or 64-hex (SHA-256) strings. These guards prevent a maliciously
  crafted `.git/HEAD` from injecting shell metacharacters into downstream
  contexts.

  ## Caching

  `get_cached_branch/0`, `get_cached_head/0`, `get_cached_remote_url/0`, and
  `get_cached_default_branch/0` use an ETS table (`claude_git_fs_cache`) that
  is invalidated when watched git files change. Call `clear_cache/0` to force
  a fresh read.
  """

  require Logger

  alias ClaudeCode.Utils.Git
  alias ClaudeCode.Utils.Git.GitConfigParser

  @cache_table :claude_git_fs_cache

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type head_result ::
          {:branch, String.t()}
          | {:detached, String.t()}
          | nil

  # ---------------------------------------------------------------------------
  # Cache helpers
  # ---------------------------------------------------------------------------

  @doc "Ensure the ETS cache table exists."
  @spec ensure_cache() :: :ok
  def ensure_cache do
    case :ets.whereis(@cache_table) do
      :undefined ->
        :ets.new(@cache_table, [:set, :public, :named_table])
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  @doc "Invalidate all cached values."
  @spec clear_cache() :: :ok
  def clear_cache do
    ensure_cache()
    :ets.delete_all_objects(@cache_table)
    :ok
  end

  # ---------------------------------------------------------------------------
  # resolveGitDir
  # ---------------------------------------------------------------------------

  @doc """
  Resolve the actual `.git` directory for a repository.

  Handles worktrees / submodules where `.git` is a file containing
  `gitdir: <path>`. Memoised per `start_path`.

  Returns `{:ok, git_dir}` or `{:error, :not_found}`.
  """
  @spec resolve_git_dir(String.t() | nil) :: {:ok, String.t()} | {:error, :not_found}
  def resolve_git_dir(start_path \\ nil) do
    ensure_cache()
    cwd = Path.expand(start_path || File.cwd!())

    case :ets.lookup(@cache_table, {:git_dir, cwd}) do
      [{_, result}] ->
        result

      [] ->
        result = do_resolve_git_dir(cwd)
        :ets.insert(@cache_table, {{:git_dir, cwd}, result})
        result
    end
  end

  defp do_resolve_git_dir(cwd) do
    case Git.find_git_root(cwd) do
      {:ok, root} ->
        git_path = Path.join(root, ".git")

        case File.stat(git_path) do
          {:ok, %{type: :regular}} ->
            # Worktree or submodule — .git is a file with `gitdir: <path>`
            case File.read(git_path) do
              {:ok, content} ->
                trimmed = String.trim(content)

                if String.starts_with?(trimmed, "gitdir:") do
                  raw_dir = trimmed |> String.slice(7, String.length(trimmed)) |> String.trim()
                  {:ok, Path.expand(raw_dir, root)}
                else
                  {:ok, git_path}
                end

              _ ->
                {:error, :not_found}
            end

          {:ok, _} ->
            # Regular repo — .git is a directory
            {:ok, git_path}

          {:error, _} ->
            {:error, :not_found}
        end

      {:error, _} ->
        {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Ref safety validation
  # ---------------------------------------------------------------------------

  @doc """
  Validate that a ref / branch name read from `.git/` is safe to use in path
  joins, as a git argument, and when interpolated into shell commands.

  Allowlist: ASCII alphanumerics, `/`, `.`, `_`, `+`, `-`, `@` only.
  Rejects leading `-` or `/`, `..`, single-dot and empty path components,
  and all shell metacharacters.
  """
  @spec is_safe_ref_name?(String.t()) :: boolean()
  def is_safe_ref_name?(name) when is_binary(name) and name != "" do
    cond do
      String.starts_with?(name, "-") -> false
      String.starts_with?(name, "/") -> false
      String.contains?(name, "..") -> false
      String.split(name, "/") |> Enum.any?(&(&1 == "." or &1 == "")) -> false
      not Regex.match?(~r/^[a-zA-Z0-9\/._+@-]+$/, name) -> false
      true -> true
    end
  end

  def is_safe_ref_name?(_), do: false

  @doc """
  Validate a git SHA: 40 hex chars (SHA-1) or 64 hex chars (SHA-256).
  Only full-length hashes are accepted.
  """
  @spec is_valid_git_sha?(String.t()) :: boolean()
  def is_valid_git_sha?(s) do
    Regex.match?(~r/^[0-9a-f]{40}$/, s) or Regex.match?(~r/^[0-9a-f]{64}$/, s)
  end

  # ---------------------------------------------------------------------------
  # readGitHead
  # ---------------------------------------------------------------------------

  @doc """
  Parse `.git/HEAD` to determine the current branch or detached SHA.

  Returns `{:branch, name}`, `{:detached, sha}`, or `nil` on failure.
  """
  @spec read_git_head(String.t()) :: head_result()
  def read_git_head(git_dir) do
    head_path = Path.join(git_dir, "HEAD")

    case File.read(head_path) do
      {:ok, content} ->
        trimmed = String.trim(content)

        cond do
          String.starts_with?(trimmed, "ref:") ->
            ref = trimmed |> String.slice(4, String.length(trimmed)) |> String.trim()

            if String.starts_with?(ref, "refs/heads/") do
              name = String.slice(ref, 11, String.length(ref))

              if is_safe_ref_name?(name) do
                {:branch, name}
              else
                nil
              end
            else
              # Unusual symref — resolve to SHA
              if is_safe_ref_name?(ref) do
                case resolve_ref(git_dir, ref) do
                  {:ok, sha} -> {:detached, sha}
                  _ -> {:detached, ""}
                end
              else
                nil
              end
            end

          is_valid_git_sha?(trimmed) ->
            {:detached, trimmed}

          true ->
            nil
        end

      _ ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # resolveRef
  # ---------------------------------------------------------------------------

  @doc """
  Resolve a git ref (e.g. `refs/heads/main`) to a commit SHA.

  Checks loose ref files first, then falls back to `packed-refs`. Follows
  symrefs. For worktrees, also checks the common gitdir.

  Returns `{:ok, sha}` or `{:error, :not_found}`.
  """
  @spec resolve_ref(String.t(), String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def resolve_ref(git_dir, ref) do
    case resolve_ref_in_dir(git_dir, ref) do
      {:ok, sha} ->
        {:ok, sha}

      _ ->
        case get_common_dir(git_dir) do
          {:ok, common} when common != git_dir ->
            resolve_ref_in_dir(common, ref)

          _ ->
            {:error, :not_found}
        end
    end
  end

  defp resolve_ref_in_dir(dir, ref) do
    loose_path = Path.join(dir, ref)

    case File.read(loose_path) do
      {:ok, content} ->
        trimmed = String.trim(content)

        cond do
          String.starts_with?(trimmed, "ref:") ->
            target = trimmed |> String.slice(4, String.length(trimmed)) |> String.trim()

            if is_safe_ref_name?(target) do
              resolve_ref(dir, target)
            else
              {:error, :not_found}
            end

          is_valid_git_sha?(trimmed) ->
            {:ok, trimmed}

          true ->
            {:error, :not_found}
        end

      _ ->
        # Try packed-refs
        resolve_ref_from_packed(dir, ref)
    end
  end

  defp resolve_ref_from_packed(dir, ref) do
    packed_path = Path.join(dir, "packed-refs")

    case File.read(packed_path) do
      {:ok, content} ->
        lines = String.split(content, "\n")

        result =
          Enum.find_value(lines, fn line ->
            cond do
              String.starts_with?(line, "#") -> nil
              String.starts_with?(line, "^") -> nil
              true ->
                case String.split(line, " ", parts: 2) do
                  [sha, ref_name] when ref_name == ref ->
                    if is_valid_git_sha?(sha), do: sha, else: nil

                  _ ->
                    nil
                end
            end
          end)

        if result, do: {:ok, result}, else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # getCommonDir
  # ---------------------------------------------------------------------------

  @doc """
  Read the `commondir` file to find the shared git directory.

  In a worktree, `commondir` points to the main repo's `.git` dir.
  Returns `{:ok, path}` or `{:error, :not_found}`.
  """
  @spec get_common_dir(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def get_common_dir(git_dir) do
    common_path = Path.join(git_dir, "commondir")

    case File.read(common_path) do
      {:ok, content} ->
        {:ok, Path.expand(String.trim(content), git_dir)}

      _ ->
        {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # readRawSymref
  # ---------------------------------------------------------------------------

  @doc """
  Read a raw symref file and extract the branch name after a known prefix.

  Returns `{:ok, branch_name}` or `{:error, :not_found}`.
  Checks loose file only — `packed-refs` doesn't store symrefs.
  """
  @spec read_raw_symref(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :not_found}
  def read_raw_symref(git_dir, ref_path, branch_prefix) do
    full_path = Path.join(git_dir, ref_path)

    case File.read(full_path) do
      {:ok, content} ->
        trimmed = String.trim(content)

        if String.starts_with?(trimmed, "ref:") do
          target = trimmed |> String.slice(4, String.length(trimmed)) |> String.trim()

          if String.starts_with?(target, branch_prefix) do
            name = String.slice(target, String.length(branch_prefix), String.length(target))

            if is_safe_ref_name?(name) do
              {:ok, name}
            else
              {:error, :not_found}
            end
          else
            {:error, :not_found}
          end
        else
          {:error, :not_found}
        end

      _ ->
        {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Cached high-level accessors
  # ---------------------------------------------------------------------------

  @doc """
  Return the current branch name, or `"HEAD"` when in detached HEAD state.
  Result is cached and invalidated when HEAD changes.
  """
  @spec get_cached_branch() :: {:ok, String.t()} | {:error, term()}
  def get_cached_branch do
    with_cache(:branch, fn ->
      case resolve_git_dir() do
        {:ok, git_dir} ->
          case read_git_head(git_dir) do
            {:branch, name} -> {:ok, name}
            {:detached, _} -> {:ok, "HEAD"}
            nil -> {:ok, "HEAD"}
          end

        _ ->
          {:ok, "HEAD"}
      end
    end)
  end

  @doc """
  Return the current HEAD SHA. Empty string when not in a git repo.
  """
  @spec get_cached_head() :: {:ok, String.t()} | {:error, term()}
  def get_cached_head do
    with_cache(:head, fn ->
      case resolve_git_dir() do
        {:ok, git_dir} ->
          case read_git_head(git_dir) do
            {:branch, name} ->
              case resolve_ref(git_dir, "refs/heads/#{name}") do
                {:ok, sha} -> {:ok, sha}
                _ -> {:ok, ""}
              end

            {:detached, sha} ->
              {:ok, sha}

            nil ->
              {:ok, ""}
          end

        _ ->
          {:ok, ""}
      end
    end)
  end

  @doc """
  Return the remote origin URL, or `nil` when unavailable.
  """
  @spec get_cached_remote_url() :: {:ok, String.t() | nil} | {:error, term()}
  def get_cached_remote_url do
    with_cache(:remote_url, fn ->
      case resolve_git_dir() do
        {:ok, git_dir} ->
          url = read_remote_url(git_dir)
          {:ok, url}

        _ ->
          {:ok, nil}
      end
    end)
  end

  @doc """
  Return the default branch name (`main` or `master`). Falls back to `"main"`.
  """
  @spec get_cached_default_branch() :: {:ok, String.t()} | {:error, term()}
  def get_cached_default_branch do
    with_cache(:default_branch, fn ->
      case resolve_git_dir() do
        {:ok, git_dir} ->
          common = case get_common_dir(git_dir) do
            {:ok, c} -> c
            _ -> git_dir
          end

          branch =
            case read_raw_symref(common, "refs/remotes/origin/HEAD", "refs/remotes/origin/") do
              {:ok, name} -> name
              _ -> detect_default_branch(common)
            end

          {:ok, branch}

        _ ->
          {:ok, "main"}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Non-cached dir-specific helpers
  # ---------------------------------------------------------------------------

  @doc """
  Read the HEAD SHA for an arbitrary directory (not using the watcher cache).
  """
  @spec get_head_for_dir(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def get_head_for_dir(cwd) do
    with {:ok, git_dir} <- resolve_git_dir(cwd),
         head when head != nil <- read_git_head(git_dir) do
      case head do
        {:branch, name} -> resolve_ref(git_dir, "refs/heads/#{name}")
        {:detached, sha} -> {:ok, sha}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Read the HEAD SHA for a git worktree directory (not the main repo).

  Unlike `get_head_for_dir/1`, reads `.git` directly as a `gitdir:` pointer
  file with no upward walk.
  """
  @spec read_worktree_head_sha(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def read_worktree_head_sha(worktree_path) do
    git_ptr_path = Path.join(worktree_path, ".git")

    with {:ok, content} <- File.read(git_ptr_path),
         trimmed = String.trim(content),
         true <- String.starts_with?(trimmed, "gitdir:") do
      raw_dir = trimmed |> String.slice(7, String.length(trimmed)) |> String.trim()
      git_dir = Path.expand(raw_dir, worktree_path)

      case read_git_head(git_dir) do
        {:branch, name} -> resolve_ref(git_dir, "refs/heads/#{name}")
        {:detached, sha} -> {:ok, sha}
        nil -> {:error, :not_found}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Read the remote origin URL for an arbitrary directory via `.git/config`.
  """
  @spec get_remote_url_for_dir(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def get_remote_url_for_dir(cwd) do
    case resolve_git_dir(cwd) do
      {:ok, git_dir} ->
        case read_remote_url(git_dir) do
          nil -> {:error, :not_found}
          url -> {:ok, url}
        end

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Check if we're in a shallow clone by looking for `<commonDir>/shallow`.
  Mere existence of the file means shallow (per git's `shallow.c`).
  """
  @spec is_shallow_clone?() :: boolean()
  def is_shallow_clone? do
    case resolve_git_dir() do
      {:ok, git_dir} ->
        common = case get_common_dir(git_dir) do
          {:ok, c} -> c
          _ -> git_dir
        end

        File.exists?(Path.join(common, "shallow"))

      _ ->
        false
    end
  end

  @doc """
  Count worktrees by reading `<commonDir>/worktrees/`. The main worktree is
  not listed there, so 1 is added.
  """
  @spec get_worktree_count_from_fs() :: non_neg_integer()
  def get_worktree_count_from_fs do
    case resolve_git_dir() do
      {:ok, git_dir} ->
        common = case get_common_dir(git_dir) do
          {:ok, c} -> c
          _ -> git_dir
        end

        worktrees_dir = Path.join(common, "worktrees")

        case File.ls(worktrees_dir) do
          {:ok, entries} -> length(entries) + 1
          _ -> 1
        end

      _ ->
        0
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp read_remote_url(git_dir) do
    # Try the git dir first (common case), then the common dir for worktrees
    with {:error, _} <- GitConfigParser.parse_git_config_value(git_dir, "remote", "origin", "url"),
         {:ok, common} <- get_common_dir(git_dir),
         true <- common != git_dir,
         {:ok, url} <- GitConfigParser.parse_git_config_value(common, "remote", "origin", "url") do
      url
    else
      {:ok, url} -> url
      _ -> nil
    end
  end

  defp detect_default_branch(common_dir) do
    Enum.find_value(["main", "master"], "main", fn candidate ->
      case resolve_ref(common_dir, "refs/remotes/origin/#{candidate}") do
        {:ok, _} -> candidate
        _ -> nil
      end
    end)
  end

  defp with_cache(key, compute) do
    ensure_cache()

    case :ets.lookup(@cache_table, key) do
      [{^key, value}] ->
        value

      [] ->
        result = compute.()
        :ets.insert(@cache_table, {key, result})
        result
    end
  end
end
