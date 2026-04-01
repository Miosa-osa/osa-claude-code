defmodule ClaudeCode.Utils.Git.Gitignore do
  @moduledoc """
  Gitignore utilities — check whether paths are git-ignored and manage the
  global gitignore file.

  Ported from: src/utils/git/gitignore.ts

  ## Functions

    * `path_gitignored?/2`           — check if a path is ignored by git
    * `global_gitignore_path/0`      — path to `~/.config/git/ignore`
    * `add_file_glob_rule_to_gitignore/2` — add a glob pattern to the global gitignore
  """

  require Logger

  alias ClaudeCode.Utils.Git

  @git_timeout_ms 10_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Check if a path is ignored by git via `git check-ignore`.

  This consults all applicable gitignore sources (repo `.gitignore` files,
  `.git/info/exclude`, and the global gitignore) with correct precedence,
  because git itself resolves it.

  Exit codes: 0 = ignored, 1 = not ignored, 128 = not in a git repo.
  Returns `false` for 128, so callers outside a git repo fail open.

  `file_path` may be absolute or relative to `cwd`.
  """
  @spec path_gitignored?(String.t(), String.t()) :: boolean()
  def path_gitignored?(file_path, cwd) do
    case System.cmd(
           "git",
           ["check-ignore", file_path],
           cd: cwd,
           stderr_to_stdout: false
         ) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc """
  Return the path to the global gitignore file (`~/.config/git/ignore`).
  """
  @spec global_gitignore_path() :: String.t()
  def global_gitignore_path do
    Path.join([System.user_home!(), ".config", "git", "ignore"])
  end

  @doc """
  Add a filename glob pattern to the global gitignore if it is not already
  covered by existing patterns.

  The pattern added is `**/<filename>`. For directory patterns (ending with
  `/`) the test path is `<filename>sample-file.txt`.

  Does nothing when:
    * `cwd` is not inside a git repo
    * the pattern is already ignored by any gitignore
    * the pattern already exists in the global gitignore file
  """
  @spec add_file_glob_rule_to_gitignore(String.t(), String.t() | nil) :: :ok
  def add_file_glob_rule_to_gitignore(filename, cwd \\ nil) do
    cwd = cwd || File.cwd!()

    case Git.dir_is_in_git_repo(cwd) do
      false ->
        :ok

      true ->
        gitignore_entry = "**/#{filename}"

        test_path =
          if String.ends_with?(filename, "/") do
            "#{filename}sample-file.txt"
          else
            filename
          end

        unless path_gitignored?(test_path, cwd) do
          write_to_global_gitignore(gitignore_entry)
        end

        :ok
    end
  rescue
    e ->
      Logger.error("[Gitignore] add_file_glob_rule_to_gitignore failed: #{Exception.message(e)}")
      :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp write_to_global_gitignore(entry) do
    path = global_gitignore_path()
    dir = Path.dirname(path)

    File.mkdir_p!(dir)

    case File.read(path) do
      {:ok, content} ->
        unless String.contains?(content, entry) do
          File.write!(path, "\n#{entry}\n", [:append])
        end

      {:error, :enoent} ->
        File.write!(path, "#{entry}\n")

      {:error, reason} ->
        Logger.warning("[Gitignore] cannot read global gitignore: #{inspect(reason)}")
    end
  end
end
