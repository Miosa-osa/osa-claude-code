defmodule ClaudeCode.Utils.Shell.BashProvider do
  @moduledoc """
  Bash shell provider implementation.

  Ported from `src/utils/shell/bashProvider.ts`.

  Creates a `ShellProvider`-compatible map for Bash/Zsh execution.

  ## Responsibilities

  * Building the full command string to pass to bash `-c`:
    - Sources the shell snapshot (if available) to restore the user environment
    - Sources session environment scripts (from `/env` commands)
    - Disables extended glob patterns for security
    - `eval`-wraps the user command (so aliases expand after sourcing)
    - Appends `pwd -P >| <cwd_file>` to track working directory changes
    - Optionally wraps the whole thing in `CLAUDE_CODE_SHELL_PREFIX`

  * Providing spawn args (`["-c", commandString]` or `["-l", "-c", ...]`)
  * Providing environment overrides (TMUX isolation, TMPDIR for sandbox,
    session env vars from `/env`)

  ## Design Note

  `createAndSaveSnapshot/1` (`ShellSnapshot`) is not yet ported — we resolve
  the snapshot promise to `nil` unconditionally, forcing login-shell mode
  (`-l` flag). Once `ShellSnapshot` is available, pass the snapshot path
  through `create_bash_shell_provider/2` opts.
  """

  alias ClaudeCode.Utils.Bash.BashPipeCommand
  alias ClaudeCode.Utils.Bash.ShellPrefix, as: ShellPrefixUtil
  alias ClaudeCode.Utils.Bash.ShellQuote
  alias ClaudeCode.Utils.Bash.ShellQuoting

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type build_exec_command_opts :: %{
          required(:id) => String.t() | integer(),
          optional(:sandbox_tmp_dir) => String.t() | nil,
          required(:use_sandbox) => boolean()
        }

  @type exec_command_result :: %{
          required(:command_string) => String.t(),
          required(:cwd_file_path) => String.t()
        }

  @type bash_provider :: %{
          required(:type) => :bash,
          required(:shell_path) => String.t(),
          required(:detached) => boolean(),
          required(:snapshot_file_path) => String.t() | nil,
          required(:current_sandbox_tmp_dir) => {:agent, pid()} | nil
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Create a Bash shell provider map.

  Options:
  * `:skip_snapshot` — skip shell snapshot creation (default: `false`, but
    snapshot creation is not yet implemented so is always skipped)
  * `:snapshot_path` — pre-computed snapshot file path (default: `nil`)
  """
  @spec create_bash_shell_provider(String.t(), keyword()) :: bash_provider()
  def create_bash_shell_provider(shell_path, opts \\ []) do
    snapshot_path = Keyword.get(opts, :snapshot_path, nil)

    # Agent holds the mutable sandbox_tmp_dir state (mirrors TS closure var)
    {:ok, sandbox_agent} = Agent.start_link(fn -> nil end)

    %{
      type: :bash,
      shell_path: shell_path,
      detached: true,
      snapshot_file_path: snapshot_path,
      current_sandbox_tmp_dir: {:agent, sandbox_agent}
    }
  end

  @doc """
  Build the exec command string and cwd file path.

  Returns `{:ok, %{command_string: ..., cwd_file_path: ...}}` or
  `{:error, reason}`.
  """
  @spec build_exec_command(bash_provider(), String.t(), build_exec_command_opts()) ::
          {:ok, exec_command_result()} | {:error, String.t()}
  def build_exec_command(provider, command, opts) do
    %{
      shell_path: shell_path,
      snapshot_file_path: snapshot_file_path,
      current_sandbox_tmp_dir: {:agent, sandbox_agent}
    } = provider

    id = Map.fetch!(opts, :id)
    use_sandbox = Map.get(opts, :use_sandbox, false)
    sandbox_tmp_dir = Map.get(opts, :sandbox_tmp_dir)

    # Stash sandboxTmpDir for get_environment_overrides
    Agent.update(sandbox_agent, fn _ -> if use_sandbox, do: sandbox_tmp_dir, else: nil end)

    # Verify snapshot is still accessible
    actual_snapshot =
      case snapshot_file_path do
        nil -> nil
        path ->
          case File.stat(path) do
            {:ok, _} -> path
            {:error, _} -> nil
          end
      end

    tmpdir = System.tmp_dir!()
    is_windows = platform() == :windows

    shell_tmpdir = if is_windows, do: windows_path_to_posix(tmpdir), else: tmpdir

    {shell_cwd_file_path, cwd_file_path} =
      if use_sandbox and sandbox_tmp_dir do
        p = Path.join(sandbox_tmp_dir, "cwd-#{id}")
        {p, p}
      else
        {Path.join(shell_tmpdir, "claude-#{id}-cwd"),
         Path.join(tmpdir, "claude-#{id}-cwd")}
      end

    # Rewrite Windows-style `2>nul` redirects
    normalized_command = ShellQuoting.rewrite_windows_null_redirect(command)
    add_stdin_redirect = ShellQuoting.should_add_stdin_redirect(normalized_command)
    quoted_command = ShellQuoting.quote_shell_command(normalized_command, add_stdin_redirect)

    # Rearrange pipe command if needed
    quoted_command =
      if String.contains?(normalized_command, "|") and add_stdin_redirect do
        BashPipeCommand.rearrange_pipe_command(normalized_command)
      else
        quoted_command
      end

    command_parts = []

    # Source snapshot file
    command_parts =
      if actual_snapshot do
        final_path =
          if platform() == :windows,
            do: windows_path_to_posix(actual_snapshot),
            else: actual_snapshot

        command_parts ++ ["source #{ShellQuote.quote([final_path])} 2>/dev/null || true"]
      else
        command_parts
      end

    # Source session environment script
    command_parts =
      case get_session_environment_script() do
        nil -> command_parts
        script -> command_parts ++ [script]
      end

    # Disable extended glob patterns
    command_parts =
      case get_disable_extglob_command(shell_path) do
        nil -> command_parts
        cmd -> command_parts ++ [cmd]
      end

    # eval-wrap the user command
    command_parts = command_parts ++ ["eval #{quoted_command}"]

    # Track working directory
    quoted_cwd = ShellQuote.quote([shell_cwd_file_path])
    command_parts = command_parts ++ ["pwd -P >| #{quoted_cwd}"]

    command_string = Enum.join(command_parts, " && ")

    # Apply CLAUDE_CODE_SHELL_PREFIX if set
    command_string =
      case System.get_env("CLAUDE_CODE_SHELL_PREFIX") do
        nil -> command_string
        prefix -> ShellPrefixUtil.format_shell_prefix_command(prefix, command_string)
      end

    {:ok, %{command_string: command_string, cwd_file_path: cwd_file_path}}
  end

  @doc """
  Return the spawn args for the shell process.

  When a snapshot path is available, skip the login shell (`-l`) flag.
  """
  @spec get_spawn_args(bash_provider(), String.t()) :: [String.t()]
  def get_spawn_args(provider, command_string) do
    skip_login_shell = provider.snapshot_file_path != nil
    if skip_login_shell do
      ["-c", command_string]
    else
      ["-l", "-c", command_string]
    end
  end

  @doc """
  Return environment variable overrides for the spawned shell process.
  """
  @spec get_environment_overrides(bash_provider(), String.t()) :: %{String.t() => String.t()}
  def get_environment_overrides(provider, command) do
    %{current_sandbox_tmp_dir: {:agent, sandbox_agent}} = provider

    sandbox_tmp_dir = Agent.get(sandbox_agent, & &1)

    env = %{}

    # TMUX isolation: set TMUX to Claude's isolated socket when tmux is in use
    env =
      case get_claude_tmux_env(command) do
        nil -> env
        tmux_val -> Map.put(env, "TMUX", tmux_val)
      end

    # Sandbox TMPDIR
    env =
      if sandbox_tmp_dir do
        posix_tmp =
          if platform() == :windows,
            do: windows_path_to_posix(sandbox_tmp_dir),
            else: sandbox_tmp_dir

        env
        |> Map.put("TMPDIR", posix_tmp)
        |> Map.put("CLAUDE_CODE_TMPDIR", posix_tmp)
        |> Map.put("TMPPREFIX", Path.join(posix_tmp, "zsh"))
      else
        env
      end

    # Apply session env vars from `/env` command
    Enum.reduce(get_session_env_vars(), env, fn {k, v}, acc ->
      Map.put(acc, k, v)
    end)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp get_disable_extglob_command(shell_path) do
    cond do
      System.get_env("CLAUDE_CODE_SHELL_PREFIX") != nil ->
        "{ shopt -u extglob || setopt NO_EXTENDED_GLOB; } >/dev/null 2>&1 || true"

      String.contains?(shell_path, "bash") ->
        "shopt -u extglob 2>/dev/null || true"

      String.contains?(shell_path, "zsh") ->
        "setopt NO_EXTENDED_GLOB 2>/dev/null || true"

      true ->
        nil
    end
  end

  defp platform do
    case :os.type() do
      {:win32, _} -> :windows
      {:unix, :darwin} -> :macos
      {:unix, _} -> :linux
    end
  end

  # Stub: convert a Windows path to POSIX (replace backslashes, drive letters)
  defp windows_path_to_posix(path) do
    path
    |> String.replace("\\", "/")
    |> String.replace(~r/^([A-Za-z]):/, "/\\1")
  end

  # Stub: return session environment script if any env vars are set
  # Full implementation would integrate with sessionEnvironment.ts
  defp get_session_environment_script do
    nil
  end

  # Stub: return Claude's isolated tmux socket path when tmux is needed
  # Full implementation would integrate with tmuxSocket.ts
  defp get_claude_tmux_env(_command) do
    nil
  end

  # Stub: return session env vars set via /env command
  # Full implementation would integrate with sessionEnvVars.ts
  defp get_session_env_vars do
    []
  end
end
