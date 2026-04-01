defmodule ClaudeCode.Tools.Bash do
  @moduledoc """
  Execute shell commands in a bash subshell.

  Ported from: src/tools/BashTool/BashTool.tsx
  Security validation ported from: src/tools/BashTool/bashSecurity.ts

  Key behaviours:
  - Commands run with a configurable timeout (default 120 s, max 600 s).
  - stdout and stderr are captured separately; exit code is included on failure.
  - Output is truncated when it exceeds the configured byte limit.
  - A working directory can be supplied; defaults to the session cwd.
  - Security validation blocks known-dangerous constructs before a shell is ever
    spawned (command substitution in certain positions, dangerous Zsh builtins,
    injection metacharacters, etc.).
  """

  use ClaudeCode.Tool

  # ── Constants ────────────────────────────────────────────────────────────────

  @default_timeout_ms 120_000
  @max_timeout_ms 600_000

  # Maximum total output bytes returned to the model.
  @max_output_bytes 100_000

  # Blocked top-level command names (exact match against the base command token).
  @blocked_commands ~w[
    dd mkfs fdisk
    sudo su doas
    passwd chpasswd
    shutdown reboot halt poweroff
  ]

  # Zsh-specific dangerous commands that can bypass security checks.
  @zsh_dangerous_commands ~w[
    zmodload emulate
    sysopen sysread syswrite sysseek
    zpty ztcp zsocket
    mapfile
    zf_rm zf_mv zf_ln zf_chmod zf_chown zf_mkdir zf_rmdir zf_chgrp
  ]

  # Shell constructs that indicate potential injection / privilege escalation.
  # These are checked against the command with safe redirections stripped out.
  @injection_patterns [
    # $() command substitution
    ~r/\$\(/,
    # ${} parameter substitution
    ~r/\$\{/,
    # $[] legacy arithmetic
    ~r/\$\[/,
    # Process substitution <() and >()
    ~r/<\(/,
    ~r/>\(/,
    # Zsh =() process substitution
    ~r/=\(/,
    # Zsh word-initial =cmd (equals expansion)
    ~r/(?:^|[\s;&|])=[a-zA-Z_]/,
    # Unescaped backtick command substitution  (handled below via hasUnescapedBacktick)
    # Zsh-style tilde expansion ~[]
    ~r/~\[/,
    # Zsh glob qualifiers
    ~r/\(e:/,
    ~r/\(\+/,
    # Zsh try/always block
    ~r/\}\s*always\s*\{/,
    # PowerShell comment syntax (defense-in-depth)
    ~r/<#/
  ]

  # ── Behaviour callbacks (required) ───────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Bash"

  @impl ClaudeCode.Tool
  def description do
    """
    Executes a given bash command and returns its output.

    The working directory persists between commands, but shell state does not. \
    The shell environment is initialized from the user's profile (bash or zsh).

    IMPORTANT: Avoid using this tool to run `find`, `grep`, `cat`, `head`, `tail`, \
    `sed`, `awk`, or `echo` commands, unless explicitly instructed or after you have \
    verified that a dedicated tool cannot accomplish your task. Instead, use the \
    appropriate dedicated tool as this will provide a much better experience for the user:

     - File search: Use Glob (NOT find or ls)
     - Content search: Use Grep (NOT grep or rg)
     - Read files: Use Read (NOT cat/head/tail)
     - Edit files: Use Edit (NOT sed/awk)
     - Write files: Use Write (NOT echo >/cat <<EOF)
     - Communication: Output text directly (NOT echo/printf)
    While the Bash tool can do similar things, it's better to use the built-in tools \
    as they provide a better user experience and make it easier to review tool calls \
    and give permission.

    # Instructions
     - If your command will create new directories or files, first use this tool to \
    run `ls` to verify the parent directory exists and is the correct location.
     - Always quote file paths that contain spaces with double quotes in your command \
    (e.g., cd "path with spaces/file.txt")
     - Try to maintain your current working directory throughout the session by using \
    absolute paths and avoiding usage of `cd`. You may use `cd` if the User explicitly requests it.
     - You may specify an optional timeout in milliseconds (up to #{@max_timeout_ms}ms \
    / #{div(@max_timeout_ms, 60_000)} minutes). By default, your command will timeout \
    after #{@default_timeout_ms}ms (#{div(@default_timeout_ms, 60_000)} minutes).
     - When issuing multiple commands:
       - If the commands are independent and can run in parallel, make multiple Bash \
    tool calls in a single message.
       - If the commands depend on each other and must run sequentially, use a single \
    Bash call with '&&' to chain them together.
       - Use ';' only when you need to run commands sequentially but don't care if \
    earlier commands fail.
       - DO NOT use newlines to separate commands (newlines are ok in quoted strings).
     - For git commands:
       - Prefer to create a new commit rather than amending an existing commit.
       - Before running destructive operations (e.g., git reset --hard, git push --force, \
    git checkout --), consider whether there is a safer alternative.
       - Never skip hooks (--no-verify) or bypass signing (--no-gpg-sign) unless the \
    user has explicitly asked for it.
     - Avoid unnecessary `sleep` commands.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "command" => %{
          "type" => "string",
          "description" => "The bash command to execute"
        },
        "timeout" => %{
          "type" => "integer",
          "description" =>
            "Optional timeout in milliseconds (max #{@max_timeout_ms}ms / " <>
              "#{div(@max_timeout_ms, 60_000)} minutes). " <>
              "Defaults to #{@default_timeout_ms}ms.",
          "minimum" => 1,
          "maximum" => @max_timeout_ms
        },
        "working_directory" => %{
          "type" => "string",
          "description" =>
            "Optional working directory for the command. Defaults to session cwd."
        }
      },
      "required" => ["command"]
    }
  end

  # ── Behaviour callbacks (optional overrides) ──────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(%{"command" => cmd}, _context) when is_binary(cmd) do
    trimmed = String.trim(cmd)

    if trimmed == "" do
      {:error, "command must not be empty", 1}
    else
      :ok
    end
  end

  def validate_input(_params, _context), do: {:error, "command is required", 1}

  @impl ClaudeCode.Tool
  def check_permissions(params, context) do
    command = Map.get(params, "command", "")
    permission_ctx = Map.get(context, :tool_permission_context, %{})
    mode = Map.get(permission_ctx, :mode, :default)

    cond do
      mode == :plan ->
        :deny

      mode == :bypass_permissions ->
        :allow

      true ->
        case security_check(command) do
          :ok -> :allow
          {:blocked, reason} -> {:ask, reason}
        end
    end
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    command = Map.get(params, "command", "")
    timeout_ms = resolve_timeout(params)
    cwd = resolve_cwd(params, context)

    with {:ok, cwd} <- validate_cwd(cwd),
         :ok <- check_security(command) do
      case run_command(command, cwd, timeout_ms) do
        {:ok, output} -> {:ok, ClaudeCode.Tool.ok_result(output)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: false

  @impl ClaudeCode.Tool
  def destructive?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: false

  @impl ClaudeCode.Tool
  def search_hint, do: "run shell commands, execute scripts, git operations"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"command" => cmd}), do: cmd
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def strict?, do: true

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp resolve_timeout(params) do
    requested =
      (Map.get(params, "timeout") || Map.get(params, :timeout))
      |> parse_integer()

    cond do
      is_nil(requested) -> @default_timeout_ms
      requested > @max_timeout_ms -> @max_timeout_ms
      requested < 1 -> @default_timeout_ms
      true -> requested
    end
  end

  defp parse_integer(nil), do: nil
  defp parse_integer(v) when is_integer(v), do: v

  defp parse_integer(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_integer(_), do: nil

  defp resolve_cwd(params, context) do
    explicit =
      Map.get(params, "working_directory") || Map.get(params, :working_directory)

    if explicit && explicit != "" do
      explicit
    else
      Map.get(context, :working_directory, System.get_env("HOME", "/tmp"))
    end
  end

  defp validate_cwd(cwd) do
    if File.dir?(cwd) do
      {:ok, cwd}
    else
      {:error, "Working directory does not exist: #{cwd}"}
    end
  end

  defp check_security(command) do
    case security_check(command) do
      :ok -> :ok
      {:blocked, reason} -> {:error, "Command blocked by security policy: #{reason}"}
    end
  end

  # ── Security checks ───────────────────────────────────────────────────────────

  defp security_check(command) do
    with :ok <- check_blocked_commands(command),
         :ok <- check_zsh_dangerous(command),
         :ok <- check_injection_patterns(command) do
      :ok
    end
  end

  defp check_blocked_commands(command) do
    base = extract_base_command(command)

    if base in @blocked_commands do
      {:blocked, "Command '#{base}' is not permitted for security reasons"}
    else
      :ok
    end
  end

  defp extract_base_command(command) do
    # Split on whitespace, skip leading VAR=value tokens, extract the binary name
    command
    |> String.split(~r/\s+/, trim: true)
    |> Enum.drop_while(&String.match?(&1, ~r/^[A-Za-z_]\w*=/))
    |> List.first("")
    |> Path.basename()
  end

  defp check_zsh_dangerous(command) do
    base = extract_base_command(command)

    if base in @zsh_dangerous_commands do
      {:blocked,
       "Command '#{base}' is a dangerous Zsh built-in that can bypass security restrictions"}
    else
      :ok
    end
  end

  defp check_injection_patterns(command) do
    # Strip obviously safe redirections before scanning for dangerous constructs.
    stripped =
      command
      |> String.replace(~r/\s+2\s*>&\s*1(?=\s|$)/, "")
      |> String.replace(~r/[012]?\s*>\s*\/dev\/null(?=\s|$)/, "")
      |> String.replace(~r/\s*<\s*\/dev\/null(?=\s|$)/, "")

    # Check unescaped backticks separately (pattern list only covers other forms)
    has_unescaped_backtick =
      stripped
      |> String.graphemes()
      |> Enum.reduce({false, false}, fn char, {escaped, found} ->
        cond do
          found -> {false, true}
          escaped -> {false, false}
          char == "\\" -> {true, false}
          char == "`" -> {false, true}
          true -> {false, false}
        end
      end)
      |> elem(1)

    if has_unescaped_backtick do
      {:blocked,
       "Command contains unescaped backtick command substitution. " <>
         "Use $() syntax instead, or escape the backticks."}
    else
      matching_pattern =
        Enum.find(@injection_patterns, fn pattern ->
          Regex.match?(pattern, stripped)
        end)

      if matching_pattern do
        {:blocked,
         "Command contains a potentially dangerous shell construct. " <>
           "If this is intentional, please confirm the operation."}
      else
        :ok
      end
    end
  end

  # ── Command execution ─────────────────────────────────────────────────────────

  defp run_command(command, cwd, timeout_ms) do
    stderr_file =
      Path.join(System.tmp_dir!(), "claude_bash_stderr_#{unique_id()}.tmp")

    # Wrap command so stderr is captured to a temp file; stdout flows normally.
    wrapped = "{ #{command}; } 2>#{shell_escape(stderr_file)}"

    task =
      Task.async(fn ->
        System.cmd(
          "bash",
          ["-c", wrapped],
          cd: cwd,
          stderr_to_stdout: false,
          env: build_env(cwd)
        )
      end)

    case Task.yield(task, timeout_ms) do
      {:ok, {stdout, exit_code}} ->
        stderr = read_and_cleanup(stderr_file)
        format_result(stdout, stderr, exit_code)

      nil ->
        Task.shutdown(task, :brutal_kill)
        cleanup_file(stderr_file)

        {:error,
         "Command timed out after #{timeout_ms}ms. " <>
           "Consider using a shorter command or increasing the timeout parameter."}

      {:exit, reason} ->
        cleanup_file(stderr_file)
        {:error, "Command process exited unexpectedly: #{inspect(reason)}"}
    end
  end

  defp build_env(cwd) do
    System.get_env()
    |> Map.put("PWD", cwd)
    |> Map.to_list()
  end

  defp format_result(stdout, stderr, exit_code) do
    stdout_out = truncate_output(stdout)

    stderr_out =
      if stderr != "" do
        "\n[stderr]\n" <> truncate_output(stderr)
      else
        ""
      end

    exit_note =
      if exit_code != 0 do
        "\n[Exit code: #{exit_code}]"
      else
        ""
      end

    {:ok, stdout_out <> stderr_out <> exit_note}
  end

  defp truncate_output(output) when byte_size(output) > @max_output_bytes do
    binary_part(output, 0, @max_output_bytes) <>
      "\n... [output truncated at #{@max_output_bytes} bytes]"
  end

  defp truncate_output(output), do: output

  defp read_and_cleanup(path) do
    content =
      case File.read(path) do
        {:ok, data} -> data
        {:error, _} -> ""
      end

    cleanup_file(path)
    content
  end

  defp cleanup_file(path) do
    File.rm(path)
    :ok
  end

  defp shell_escape(path) do
    "'" <> String.replace(path, "'", "'\\''") <> "'"
  end

  defp unique_id do
    :erlang.unique_integer([:positive]) |> Integer.to_string()
  end
end
