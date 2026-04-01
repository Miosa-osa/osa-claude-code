defmodule ClaudeCode.Utils.Git do
  @moduledoc """
  Git utility functions: repository detection, status, branch, log, and
  common operations.

  Ported from: src/utils/git.ts

  All operations that run a `git` subprocess follow a non-throwing pattern:
  they return `{:ok, result}` or `{:error, reason}` rather than raising.

  ## Repository Detection

  `find_git_root/1` walks the directory tree upward looking for a `.git`
  entry (which may be either a directory for regular repos or a file for
  worktrees / submodules).

  `find_canonical_git_root/1` builds on that and follows the `.git` →
  `gitdir:` → `commondir` chain to resolve worktrees back to the main
  repository root.

  ## Caching

  Both root-finding functions memoize results in an ETS table keyed by the
  starting path. The cache is process-local unless a shared ETS table name
  is provided. Call `clear_cache/0` to invalidate.
  """

  require Logger

  # Name of the ETS table used for memoising git root lookups.
  @cache_table :claude_git_root_cache
  # Maximum entries before LRU eviction (mirrors TS memoizeWithLRU 50-entry cap).
  @max_cache_entries 50

  # Timeout for git subprocess calls (milliseconds).
  @git_timeout_ms 10_000

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type git_status :: %{
          staged: [String.t()],
          unstaged: [String.t()],
          untracked: [String.t()],
          conflicted: [String.t()]
        }

  @type git_log_entry :: %{
          hash: String.t(),
          short_hash: String.t(),
          author_name: String.t(),
          author_email: String.t(),
          author_date: String.t(),
          subject: String.t(),
          body: String.t()
        }

  @type git_diff_stat :: %{
          files_changed: non_neg_integer(),
          insertions: non_neg_integer(),
          deletions: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Cache helpers
  # ---------------------------------------------------------------------------

  @doc """
  Ensure the ETS cache table exists. Safe to call multiple times.
  """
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

  @doc """
  Invalidate all cached git root lookups.
  """
  @spec clear_cache() :: :ok
  def clear_cache do
    ensure_cache()
    :ets.delete_all_objects(@cache_table)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Repository detection
  # ---------------------------------------------------------------------------

  @doc """
  Find the git repository root by walking up from `start_path`.

  Returns `{:ok, root_path}` if a `.git` entry is found, or `{:error, :not_found}`
  if no git repository encloses `start_path`.

  Results are memoised in an ETS table (max #{@max_cache_entries} entries).
  """
  @spec find_git_root(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def find_git_root(start_path) when is_binary(start_path) do
    ensure_cache()
    resolved = Path.expand(start_path)

    case :ets.lookup(@cache_table, {:root, resolved}) do
      [{_, result}] ->
        result

      [] ->
        result = do_find_git_root(resolved)
        maybe_insert_cache({:root, resolved}, result)
        result
    end
  end

  @doc """
  Find the canonical (main repository) root, resolving through worktrees.

  For a regular repository this is identical to `find_git_root/1`.
  For a worktree the `.git` file is read, the `commondir` is resolved, and
  the working directory of the *main* repository is returned.

  Returns `{:ok, canonical_root}` or `{:error, :not_found}`.
  """
  @spec find_canonical_git_root(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def find_canonical_git_root(start_path) when is_binary(start_path) do
    ensure_cache()
    resolved = Path.expand(start_path)

    case :ets.lookup(@cache_table, {:canonical, resolved}) do
      [{_, result}] ->
        result

      [] ->
        result =
          case find_git_root(resolved) do
            {:error, :not_found} ->
              {:error, :not_found}

            {:ok, git_root} ->
              resolve_canonical_root(git_root)
          end

        maybe_insert_cache({:canonical, resolved}, result)
        result
    end
  end

  @doc """
  Check whether `path` is inside a git repository.
  """
  @spec git_repo?(String.t()) :: boolean()
  def git_repo?(path) when is_binary(path) do
    case find_git_root(path) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Check whether `path` is exactly at the root of a git repository (not a subdirectory).
  """
  @spec at_git_root?(String.t()) :: boolean()
  def at_git_root?(path) when is_binary(path) do
    case find_git_root(path) do
      {:ok, root} ->
        Path.expand(path) == Path.expand(root)

      {:error, _} ->
        false
    end
  end

  # ---------------------------------------------------------------------------
  # Status / branch / log
  # ---------------------------------------------------------------------------

  @doc """
  Return the current branch name for the repository containing `cwd`.

  Returns `{:ok, branch_name}` or `{:error, reason}`.
  On detached HEAD state the commit hash is returned instead.
  """
  @spec get_branch(String.t()) :: {:ok, String.t()} | {:error, term()}
  def get_branch(cwd \\ ".") do
    case run_git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: cwd) do
      {:ok, "HEAD\n"} ->
        # Detached HEAD — return short hash instead
        case run_git(["rev-parse", "--short", "HEAD"], cwd: cwd) do
          {:ok, hash} -> {:ok, String.trim(hash)}
          error -> error
        end

      {:ok, branch} ->
        {:ok, String.trim(branch)}

      error ->
        error
    end
  end

  @doc """
  Return the default branch (usually `main` or `master`) for the remote.

  Queries `origin/HEAD`; falls back to `main` if that fails.
  """
  @spec get_default_branch(String.t()) :: {:ok, String.t()} | {:error, term()}
  def get_default_branch(cwd \\ ".") do
    case run_git(["rev-parse", "--abbrev-ref", "origin/HEAD"], cwd: cwd) do
      {:ok, output} ->
        branch =
          output
          |> String.trim()
          |> String.replace_prefix("origin/", "")

        {:ok, branch}

      {:error, _} ->
        # Try to detect by checking which of main/master exists
        detect_default_branch(cwd)
    end
  end

  @doc """
  Return the HEAD commit SHA for the repository containing `cwd`.
  """
  @spec get_head_sha(String.t()) :: {:ok, String.t()} | {:error, term()}
  def get_head_sha(cwd \\ ".") do
    case run_git(["rev-parse", "HEAD"], cwd: cwd) do
      {:ok, sha} -> {:ok, String.trim(sha)}
      error -> error
    end
  end

  @doc """
  Return the `git status --porcelain` output parsed into staged / unstaged /
  untracked / conflicted file lists.
  """
  @spec get_status(String.t()) :: {:ok, git_status()} | {:error, term()}
  def get_status(cwd \\ ".") do
    case run_git(["status", "--porcelain=v1", "-z"], cwd: cwd) do
      {:ok, output} -> {:ok, parse_status_porcelain(output)}
      error -> error
    end
  end

  @doc """
  Return a list of staged files (relative to the repository root).
  """
  @spec get_staged_files(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def get_staged_files(cwd \\ ".") do
    case run_git(["diff", "--cached", "--name-only"], cwd: cwd) do
      {:ok, output} ->
        files =
          output
          |> String.split("\n", trim: true)
          |> Enum.reject(&(&1 == ""))

        {:ok, files}

      error ->
        error
    end
  end

  @doc """
  Return `git log` entries, most recent first.

  Options:
    * `:limit`  — maximum number of entries (default 20)
    * `:format` — custom `--pretty=format:` string (optional)
  """
  @spec get_log(String.t(), keyword()) :: {:ok, [git_log_entry()]} | {:error, term()}
  def get_log(cwd \\ ".", opts \\ []) do
    limit = Keyword.get(opts, :limit, 20)

    separator = "\x1F"
    record_sep = "\x1E"

    format =
      "%H#{separator}%h#{separator}%an#{separator}%ae#{separator}%aI#{separator}%s#{separator}%b#{record_sep}"

    args = ["log", "--pretty=format:#{format}", "-n", to_string(limit)]

    case run_git(args, cwd: cwd) do
      {:ok, output} ->
        entries =
          output
          |> String.split(record_sep, trim: true)
          |> Enum.map(&parse_log_entry(&1, separator))
          |> Enum.reject(&is_nil/1)

        {:ok, entries}

      error ->
        error
    end
  end

  @doc """
  Return a `--stat` summary for the diff between `ref1` and `ref2`.

  `ref2` defaults to `"HEAD"` when omitted.
  """
  @spec get_diff_stat(String.t(), String.t(), String.t()) ::
          {:ok, git_diff_stat()} | {:error, term()}
  def get_diff_stat(ref1, ref2 \\ "HEAD", cwd \\ ".") do
    case run_git(["diff", "--stat", ref1, ref2], cwd: cwd) do
      {:ok, output} -> {:ok, parse_diff_stat(output)}
      error -> error
    end
  end

  @doc """
  Return the remote URL for the repository at `cwd` (defaults to `origin`).
  """
  @spec get_remote_url(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def get_remote_url(cwd \\ ".", remote \\ "origin") do
    case run_git(["remote", "get-url", remote], cwd: cwd) do
      {:ok, url} -> {:ok, String.trim(url)}
      error -> error
    end
  end

  @doc """
  Stage one or more files.
  """
  @spec stage_files([String.t()], String.t()) :: :ok | {:error, term()}
  def stage_files(files, cwd \\ ".") when is_list(files) do
    case run_git(["add", "--"] ++ files, cwd: cwd) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Create a commit with the given message.

  Options:
    * `:author_name`  — override author name
    * `:author_email` — override author email
  """
  @spec commit(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def commit(message, cwd \\ ".", opts \\ []) when is_binary(message) do
    args = ["commit", "-m", message]

    env =
      []
      |> maybe_add_env("GIT_AUTHOR_NAME", Keyword.get(opts, :author_name))
      |> maybe_add_env("GIT_AUTHOR_EMAIL", Keyword.get(opts, :author_email))

    case run_git(args, cwd: cwd, env: env) do
      {:ok, output} -> {:ok, String.trim(output)}
      error -> error
    end
  end

  @doc """
  Check whether the git index is in a transient state (rebase, merge,
  cherry-pick, bisect).
  """
  @spec transient_git_state?(String.t()) :: boolean()
  def transient_git_state?(cwd \\ ".") do
    case find_git_dir(cwd) do
      {:error, _} ->
        false

      {:ok, git_dir} ->
        indicators = [
          "rebase-merge",
          "rebase-apply",
          "MERGE_HEAD",
          "CHERRY_PICK_HEAD",
          "BISECT_LOG"
        ]

        Enum.any?(indicators, fn name ->
          File.exists?(Path.join(git_dir, name))
        end)
    end
  end

  @doc """
  Resolve the `.git` directory for the repository at `cwd`.

  For a regular repo this is `<root>/.git/`.
  For a worktree `.git` is a file; this function reads it and returns the
  resolved absolute path.
  """
  @spec find_git_dir(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def find_git_dir(cwd \\ ".") do
    case find_git_root(cwd) do
      {:error, :not_found} ->
        {:error, :not_found}

      {:ok, root} ->
        git_path = Path.join(root, ".git")

        case File.stat(git_path) do
          {:ok, %{type: :directory}} ->
            {:ok, git_path}

          {:ok, %{type: :regular}} ->
            # Worktree: .git is a file containing "gitdir: <path>"
            case File.read(git_path) do
              {:ok, content} ->
                case Regex.run(~r/^gitdir:\s*(.+)$/m, String.trim(content)) do
                  [_, relative] ->
                    abs = Path.expand(String.trim(relative), root)
                    {:ok, abs}

                  _ ->
                    {:error, :not_found}
                end

              {:error, _} ->
                {:error, :not_found}
            end

          {:error, _} ->
            {:error, :not_found}
        end
    end
  end

  @doc """
  Run an arbitrary git command in `cwd` and return `{:ok, stdout}` or
  `{:error, {exit_code, stderr}}`.
  """
  @spec run_git([String.t()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def run_git(args, opts \\ []) when is_list(args) do
    cwd = Keyword.get(opts, :cwd, ".")
    extra_env = Keyword.get(opts, :env, [])
    timeout = Keyword.get(opts, :timeout, @git_timeout_ms)

    base_env = [{"GIT_TERMINAL_PROMPT", "0"}]
    env = base_env ++ extra_env

    port_opts = [
      :binary,
      :exit_status,
      {:cd, cwd},
      {:env, env},
      :stderr_to_stdout
    ]

    git_exe = git_executable()

    try do
      port = Port.open({:spawn_executable, git_exe}, port_opts ++ [{:args, args}])
      collect_port_output(port, timeout)
    rescue
      e ->
        {:error, {:spawn_failed, Exception.message(e)}}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec do_find_git_root(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  defp do_find_git_root(path) do
    git_path = Path.join(path, ".git")

    cond do
      File.exists?(git_path) ->
        # NFC normalisation for macOS HFS+
        {:ok, path}

      path == Path.dirname(path) ->
        # Reached filesystem root
        {:error, :not_found}

      true ->
        do_find_git_root(Path.dirname(path))
    end
  end

  @spec resolve_canonical_root(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  defp resolve_canonical_root(git_root) do
    git_file = Path.join(git_root, ".git")

    case File.stat(git_file) do
      {:ok, %{type: :directory}} ->
        # Regular repo
        {:ok, git_root}

      {:ok, %{type: :regular}} ->
        # Worktree — follow gitdir chain
        case File.read(git_file) do
          {:ok, content} ->
            case Regex.run(~r/^gitdir:\s*(.+)$/m, String.trim(content)) do
              [_, relative] ->
                worktree_git_dir = Path.expand(String.trim(relative), git_root)
                commondir_file = Path.join(worktree_git_dir, "commondir")

                case File.read(commondir_file) do
                  {:ok, common_relative} ->
                    common_dir =
                      Path.expand(String.trim(common_relative), worktree_git_dir)

                    if Path.basename(common_dir) == ".git" do
                      {:ok, Path.dirname(common_dir)}
                    else
                      # Bare repo worktree
                      {:ok, common_dir}
                    end

                  {:error, _} ->
                    # Submodule (no commondir) — use worktree root
                    {:ok, git_root}
                end

              _ ->
                {:ok, git_root}
            end

          {:error, _} ->
            {:ok, git_root}
        end

      _ ->
        {:error, :not_found}
    end
  end

  @spec parse_status_porcelain(String.t()) :: git_status()
  defp parse_status_porcelain(output) do
    # NUL-separated porcelain v1 output (-z flag)
    entries = String.split(output, "\0", trim: true)

    Enum.reduce(entries, %{staged: [], unstaged: [], untracked: [], conflicted: []}, fn entry,
                                                                                        acc ->
      if byte_size(entry) < 3 do
        acc
      else
        xy = String.slice(entry, 0, 2)
        file = String.slice(entry, 3, byte_size(entry))

        x = String.at(xy, 0)
        y = String.at(xy, 1)

        cond do
          x in ["D", "D", "U"] and y in ["D", "U"] ->
            %{acc | conflicted: [file | acc.conflicted]}

          x != " " and x != "?" ->
            %{acc | staged: [file | acc.staged]}

          y != " " and y != "?" ->
            %{acc | unstaged: [file | acc.unstaged]}

          x == "?" ->
            %{acc | untracked: [file | acc.untracked]}

          true ->
            acc
        end
      end
    end)
  end

  @spec parse_log_entry(String.t(), String.t()) :: git_log_entry() | nil
  defp parse_log_entry(entry, separator) do
    parts = String.split(entry, separator)

    case parts do
      [hash, short_hash, author_name, author_email, author_date, subject | body_parts] ->
        %{
          hash: String.trim(hash),
          short_hash: String.trim(short_hash),
          author_name: String.trim(author_name),
          author_email: String.trim(author_email),
          author_date: String.trim(author_date),
          subject: String.trim(subject),
          body: body_parts |> Enum.join(separator) |> String.trim()
        }

      _ ->
        nil
    end
  end

  @spec parse_diff_stat(String.t()) :: git_diff_stat()
  defp parse_diff_stat(output) do
    # Last line is summary: "N files changed, M insertions(+), K deletions(-)"
    lines = String.split(output, "\n", trim: true)
    summary = List.last(lines) || ""

    files =
      case Regex.run(~r/(\d+) files? changed/, summary) do
        [_, n] -> String.to_integer(n)
        _ -> 0
      end

    insertions =
      case Regex.run(~r/(\d+) insertions?\(\+\)/, summary) do
        [_, n] -> String.to_integer(n)
        _ -> 0
      end

    deletions =
      case Regex.run(~r/(\d+) deletions?\(-\)/, summary) do
        [_, n] -> String.to_integer(n)
        _ -> 0
      end

    %{files_changed: files, insertions: insertions, deletions: deletions}
  end

  @spec detect_default_branch(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp detect_default_branch(cwd) do
    case run_git(["branch", "-r", "--list", "origin/main"], cwd: cwd) do
      {:ok, output} when output != "" ->
        {:ok, "main"}

      _ ->
        case run_git(["branch", "-r", "--list", "origin/master"], cwd: cwd) do
          {:ok, output} when output != "" ->
            {:ok, "master"}

          _ ->
            {:ok, "main"}
        end
    end
  end

  @spec collect_port_output(port(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, term()}
  defp collect_port_output(port, timeout) do
    collect_port_output(port, timeout, [])
  end

  defp collect_port_output(port, timeout, acc) do
    receive do
      {^port, {:data, data}} ->
        collect_port_output(port, timeout, [data | acc])

      {^port, {:exit_status, 0}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {^port, {:exit_status, code}} ->
        output = acc |> Enum.reverse() |> IO.iodata_to_binary()
        {:error, {:exit_code, code, output}}
    after
      timeout ->
        Port.close(port)
        {:error, :timeout}
    end
  end

  @spec git_executable() :: String.t()
  defp git_executable do
    System.find_executable("git") || "git"
  end

  @spec maybe_insert_cache(term(), term()) :: :ok
  defp maybe_insert_cache(key, value) do
    size = :ets.info(@cache_table, :size)

    if size >= @max_cache_entries do
      # Simple eviction: delete one random entry (LRU would need timestamps)
      case :ets.first(@cache_table) do
        :"$end_of_table" -> :ok
        first_key -> :ets.delete(@cache_table, first_key)
      end
    end

    :ets.insert(@cache_table, {key, value})
    :ok
  end

  @spec maybe_add_env([{String.t(), String.t()}], String.t(), String.t() | nil) ::
          [{String.t(), String.t()}]
  defp maybe_add_env(env, _key, nil), do: env
  defp maybe_add_env(env, key, value), do: [{key, value} | env]
end
