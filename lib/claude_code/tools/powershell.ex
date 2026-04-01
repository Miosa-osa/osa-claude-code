defmodule ClaudeCode.Tools.PowerShell do
  @moduledoc """
  Execute PowerShell commands (Windows and cross-platform pwsh support).

  Ported from:
    src/tools/PowerShellTool/PowerShellTool.tsx
    src/tools/PowerShellTool/powershellSecurity.ts
    src/tools/PowerShellTool/gitSafety.ts
    src/tools/PowerShellTool/prompt.ts
    src/tools/PowerShellTool/readOnlyValidation.ts

  ## Security model

  All commands pass through a multi-layer regex-based security analysis before
  execution.  The analysis mirrors the checks in `powershellSecurity.ts` but
  operates on raw command text rather than a PowerShell AST (the Elixir port
  runs in contexts where a native PS parser may not be available).

  Detected patterns trigger an `:ask` permission result (requiring explicit user
  approval), never a hard block.  The goal is to surface intent rather than
  prevent execution — identical to the TypeScript behaviour.

  Checks performed (in order):
  1. Invoke-Expression / iex — eval equivalent
  2. Encoded command (`-EncodedCommand`) — obfuscated intent
  3. Nested PowerShell process spawning
  4. Download cradles (IWR | IEX, Invoke-WebRequest piped to execution)
  5. Standalone download utilities (Start-BitsTransfer, certutil -urlcache)
  6. Add-Type — compiles .NET code at runtime
  7. New-Object -ComObject — COM object instantiation
  8. Invoke-Item / ii — ShellExecute on arbitrary files
  9. Scheduled task primitives (Register-ScheduledTask, schtasks /create)
  10. ForEach-Object -MemberName — method invocation by string name
  11. Start-Process -Verb RunAs — privilege escalation via UAC
  12. Script block with dangerous cmdlets
  13. WMI/CIM process spawning (Invoke-WmiMethod, Invoke-CimMethod)
  14. Module loading (Import-Module, Install-Module)
  15. Runtime state manipulation (Set-Alias, Set-Variable)
  16. Environment variable modification via write cmdlets
  17. Subexpression syntax `$(...)` — hidden command execution
  18. Start-Sleep blocking guard

  Read-only detection follows the same allowlist approach as the TypeScript
  `isReadOnlyCommand` helper.

  ## Windows-only guard

  On Linux/macOS, the tool is always available (pwsh is a native binary).
  On Windows, the tool checks that `pwsh.exe` or `powershell.exe` is in PATH
  and returns a helpful error when neither is found.

  ## Output

  stdout and stderr are captured separately.  The combined output is truncated
  when it exceeds `@max_output_bytes`.  Non-zero exit codes are appended as
  `[Exit code: N]`.
  """

  use ClaudeCode.Tool

  import Bitwise, only: [band: 2]

  require Logger

  @tool_name "PowerShell"
  @default_timeout_ms 120_000
  @max_timeout_ms 600_000
  @max_output_bytes 100_000

  # ---------------------------------------------------------------------------
  # Read-only cmdlet allowlist (mirrors readOnlyValidation.ts)
  # ---------------------------------------------------------------------------

  @read_only_cmdlets ~w[
    get-content get-item get-childitem get-location get-process get-service
    get-command get-help get-member get-variable get-alias get-module
    get-installedmodule get-packageprovider get-psdrive get-psprovider
    get-eventlog get-winevent get-date get-host get-computerinfo
    get-netadapter get-netipconfiguration get-netipaddress
    get-netroute get-nettcpconnection get-disk get-volume get-partition
    get-acl get-authenticodesignature get-certificate get-pfxcertificate
    get-filehash get-random get-culture get-uiculture get-timezone
    get-uptime get-error get-history get-job get-scheduledjob
    get-scheduledtask get-appxpackage get-hotfix
    resolve-path split-path join-path convert-path test-path
    measure-object compare-object select-object sort-object group-object
    where-object format-table format-list format-wide format-hex format-custom
    out-string out-file out-host out-null out-gridview
    import-csv import-clixml convertfrom-csv convertfrom-json
    convertfrom-xml select-xml convertfrom-string
    read-host
    dir ls cat type pwd echo cls clear
    test-connection test-netconnection
    invoke-webrequest invoke-restmethod
  ] |> MapSet.new()

  # Aliases for read-only cmdlets
  @read_only_aliases %{
    "gci" => "get-childitem",
    "dir" => "get-childitem",
    "ls" => "get-childitem",
    "gc" => "get-content",
    "cat" => "get-content",
    "type" => "get-content",
    "gi" => "get-item",
    "gl" => "get-location",
    "pwd" => "get-location",
    "gps" => "get-process",
    "ps" => "get-process",
    "gsv" => "get-service",
    "gcm" => "get-command",
    "gm" => "get-member",
    "gv" => "get-variable",
    "gal" => "get-alias",
    "gmo" => "get-module",
    "measure" => "measure-object",
    "compare" => "compare-object",
    "select" => "select-object",
    "sort" => "sort-object",
    "group" => "group-object",
    "where" => "where-object",
    "?" => "where-object",
    "ft" => "format-table",
    "fl" => "format-list",
    "fw" => "format-wide",
    "fc" => "format-custom",
    "iwr" => "invoke-webrequest",
    "irm" => "invoke-restmethod"
  }

  # ---------------------------------------------------------------------------
  # ClaudeCode.Tool behaviour
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def name, do: @tool_name

  @impl ClaudeCode.Tool
  def description do
    """
    Executes a given PowerShell command with optional timeout. Working directory \
    persists between commands; shell state (variables, functions) does not.

    IMPORTANT: This tool is for terminal operations via PowerShell: git, npm, docker, \
    and PS cmdlets. DO NOT use it for file operations (reading, writing, editing, \
    searching, finding files) — use the specialized tools for this instead.

    PowerShell Syntax Notes:
     - Variables use $ prefix: $myVar = "value"
     - Escape character is backtick (`), not backslash
     - Use Verb-Noun cmdlet naming: Get-ChildItem, Set-Location, New-Item, Remove-Item
     - Common aliases: ls (Get-ChildItem), cd (Set-Location), cat (Get-Content), rm (Remove-Item)
     - Pipe operator | works similarly to bash but passes objects, not text
     - Use Select-Object, Where-Object, ForEach-Object for filtering and transformation
     - String interpolation: "Hello $name" or "Hello $($obj.Property)"
     - Environment variables: read with $env:NAME, set with $env:NAME = "value"

    Interactive and blocking commands (will hang — this tool runs with -NonInteractive):
     - NEVER use Read-Host, Get-Credential, Out-GridView, or pause
     - Add -Confirm:$false when using destructive cmdlets to suppress confirmation prompts
     - Never use git rebase -i, git add -i, or other interactive commands

    Usage notes:
     - You can specify an optional timeout in milliseconds (up to #{@max_timeout_ms}ms).
       If not specified, commands will timeout after #{@default_timeout_ms}ms.
     - Avoid PowerShell for tasks that have dedicated tools:
       - File search: Use Glob (NOT Get-ChildItem -Recurse)
       - Content search: Use Grep (NOT Select-String)
       - Read files: Use FileRead (NOT Get-Content)
       - Write files: Use FileWrite (NOT Set-Content/Out-File)
     - For git commands, prefer creating a new commit over amending. Never skip hooks.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "command" => %{
          "type" => "string",
          "description" => "The PowerShell command to execute"
        },
        "timeout" => %{
          "type" => "integer",
          "description" =>
            "Optional timeout in milliseconds (max #{@max_timeout_ms}ms). " <>
              "Defaults to #{@default_timeout_ms}ms.",
          "minimum" => 1,
          "maximum" => @max_timeout_ms
        },
        "description" => %{
          "type" => "string",
          "description" => "A short description of what this command does (displayed to the user)"
        },
        "working_directory" => %{
          "type" => "string",
          "description" => "Optional working directory. Defaults to session cwd."
        }
      },
      "required" => ["command"],
      "additionalProperties" => false
    }
  end

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: @max_output_bytes

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: false

  @impl ClaudeCode.Tool
  def read_only?(%{"command" => cmd}) when is_binary(cmd) do
    is_read_only_command?(cmd)
  end

  def read_only?(_), do: false

  @impl ClaudeCode.Tool
  def destructive?(%{"command" => cmd}) when is_binary(cmd) do
    not is_read_only_command?(cmd)
  end

  def destructive?(_), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "execute PowerShell commands, Windows cmdlets, git operations"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"command" => cmd}), do: cmd
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def strict?, do: true

  # ---------------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def validate_input(%{"command" => cmd}, _context) when is_binary(cmd) do
    trimmed = String.trim(cmd)

    cond do
      trimmed == "" ->
        {:error, "command must not be empty", 1}

      not powershell_available?() ->
        {:error,
         "PowerShell (pwsh or powershell) is not available on this system. " <>
           "Install PowerShell 7+ from https://aka.ms/powershell and try again.",
         2}

      true ->
        case detect_blocked_sleep(cmd) do
          nil -> :ok
          msg -> {:error, "Blocked sleep pattern detected: #{msg}", 3}
        end
    end
  end

  def validate_input(_params, _context), do: {:error, "command is required", 1}

  # ---------------------------------------------------------------------------
  # Permissions
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def check_permissions(%{"command" => cmd}, context) do
    permission_ctx = Map.get(context, :tool_permission_context, %{})
    mode = Map.get(permission_ctx, :mode, :default)

    cond do
      mode == :plan ->
        :deny

      mode == :bypass_permissions ->
        :allow

      true ->
        case security_check(cmd) do
          :ok -> :allow
          {:ask, reason} -> {:ask, reason}
        end
    end
  end

  def check_permissions(_params, _context), do: :allow

  # ---------------------------------------------------------------------------
  # Execution
  # ---------------------------------------------------------------------------

  @impl ClaudeCode.Tool
  def execute(params, context) do
    command = Map.get(params, "command", "")
    timeout_ms = resolve_timeout(params)
    cwd = resolve_cwd(params, context)

    with {:ok, cwd} <- validate_cwd(cwd, context),
         :ok <- check_security_for_execute(command) do
      run_powershell(command, cwd, timeout_ms)
    end
  end

  # ---------------------------------------------------------------------------
  # Security checks (ported from powershellSecurity.ts)
  # Regex-based rather than AST-based; same check categories and messages.
  # ---------------------------------------------------------------------------

  @doc """
  Check a PowerShell command string for dangerous patterns.

  Returns `:ok` when the command appears safe, or `{:ask, reason}` when a
  dangerous pattern is detected.  This never returns a hard block — matching the
  TypeScript `powershellCommandIsSafe` that returns `behavior: 'ask'`.
  """
  @spec security_check(String.t()) :: :ok | {:ask, String.t()}
  def security_check(command) when is_binary(command) do
    checks = [
      &check_invoke_expression/1,
      &check_encoded_command/1,
      &check_nested_powershell/1,
      &check_download_cradles/1,
      &check_download_utilities/1,
      &check_add_type/1,
      &check_com_object/1,
      &check_invoke_item/1,
      &check_scheduled_task/1,
      &check_foreach_member_name/1,
      &check_start_process_runas/1,
      &check_dangerous_script_block_cmdlets/1,
      &check_wmi_process_spawn/1,
      &check_module_loading/1,
      &check_runtime_state_manipulation/1,
      &check_env_var_write/1,
      &check_subexpressions/1
    ]

    Enum.reduce_while(checks, :ok, fn check, :ok ->
      case check.(command) do
        :ok -> {:cont, :ok}
        {:ask, reason} -> {:halt, {:ask, reason}}
      end
    end)
  end

  # 1. Invoke-Expression / iex
  defp check_invoke_expression(cmd) do
    lower = String.downcase(cmd)

    if Regex.match?(~r/\binvoke-expression\b|\biex\b/, lower) do
      {:ask, "Command uses Invoke-Expression which can execute arbitrary code"}
    else
      :ok
    end
  end

  # 2. Encoded command — -EncodedCommand / -enc / -e
  defp check_encoded_command(cmd) do
    # Match -EncodedCommand or its abbreviations (-enc, -en, -e) with alt dashes too.
    # Literal U+2013 en-dash, U+2014 em-dash, U+2015 horizontal bar are PS-accepted.
    if Regex.match?(~r/(?i)[-–—―\/]en?c(?:odedcommand)?/, cmd) and
         Regex.match?(~r/(?i)(?:pwsh|powershell)/, cmd) do
      {:ask, "Command uses encoded parameters which obscure intent"}
    else
      :ok
    end
  end

  # 3. Nested PowerShell process
  defp check_nested_powershell(cmd) do
    lower = String.downcase(cmd)

    if Regex.match?(
         ~r/(?:^|[\s;|&`])(?:pwsh|pwsh\.exe|powershell|powershell\.exe)(?:\s|$)/,
         lower
       ) do
      {:ask, "Command spawns a nested PowerShell process which cannot be validated"}
    else
      :ok
    end
  end

  # 4. Download cradles — downloader piped to IEX
  @downloader_pattern ~r/(?i)\b(?:invoke-webrequest|iwr|invoke-restmethod|irm|new-object|start-bitstransfer)\b/
  @iex_pattern ~r/(?i)\b(?:invoke-expression|iex)\b/

  defp check_download_cradles(cmd) do
    # Check for pipe between downloader and IEX in the same pipeline segment
    has_downloader = Regex.match?(@downloader_pattern, cmd)
    has_iex = Regex.match?(@iex_pattern, cmd)

    # Also check per-pipeline-segment for piped cradle
    per_segment =
      if has_downloader and has_iex do
        cmd
        |> String.split(~r/[;|]/)
        |> Enum.any?(fn segment ->
          Regex.match?(@downloader_pattern, segment) and Regex.match?(@iex_pattern, segment)
        end)
      else
        false
      end

    # Cross-statement: any downloader + any iex anywhere = download cradle
    cross_statement = has_downloader and has_iex

    if per_segment or cross_statement do
      {:ask, "Command downloads and executes remote code"}
    else
      :ok
    end
  end

  # 5. Standalone download utilities
  defp check_download_utilities(cmd) do
    lower = String.downcase(cmd)

    cond do
      Regex.match?(~r/\bstart-bitstransfer\b/, lower) ->
        {:ask, "Command downloads files via BITS transfer"}

      Regex.match?(~r/\bcertutil(?:\.exe)?\b/, lower) and
          Regex.match?(~r/[-\/]urlcache\b/, lower) ->
        {:ask, "Command uses certutil to download from a URL"}

      Regex.match?(~r/\bbitsadmin(?:\.exe)?\b/, lower) and
          Regex.match?(~r/[\/]transfer\b/, lower) ->
        {:ask, "Command downloads files via BITS transfer"}

      true ->
        :ok
    end
  end

  # 6. Add-Type
  defp check_add_type(cmd) do
    if Regex.match?(~r/(?i)\badd-type\b/, cmd) do
      {:ask, "Command compiles and loads .NET code"}
    else
      :ok
    end
  end

  # 7. New-Object -ComObject
  defp check_com_object(cmd) do
    lower = String.downcase(cmd)

    if Regex.match?(~r/\bnew-object\b/, lower) and
         Regex.match?(~r/[-–—―\/]com(?:object)?(?:\s|:)/, lower) do
      {:ask, "Command instantiates a COM object which may have execution capabilities"}
    else
      :ok
    end
  end

  # 8. Invoke-Item / ii
  defp check_invoke_item(cmd) do
    if Regex.match?(~r/(?i)(?:^|[\s;|&])\b(?:invoke-item|ii)\b/, cmd) do
      {:ask,
       "Invoke-Item opens files with the default handler (ShellExecute). " <>
         "On executable files this runs arbitrary code."}
    else
      :ok
    end
  end

  # 9. Scheduled task primitives
  @scheduled_task_cmdlets ~w[
    register-scheduledtask new-scheduledtask
    new-scheduledtaskaction set-scheduledtask
  ]

  defp check_scheduled_task(cmd) do
    lower = String.downcase(cmd)

    matching_cmdlet =
      Enum.find(@scheduled_task_cmdlets, fn c -> Regex.match?(~r/\b#{c}\b/, lower) end)

    cond do
      matching_cmdlet ->
        {:ask, "#{matching_cmdlet} creates or modifies a scheduled task (persistence primitive)"}

      Regex.match?(~r/\bschtasks(?:\.exe)?\b/, lower) and
          Regex.match?(~r/[-\/](?:create|change)\b/, lower) ->
        {:ask, "schtasks with create/change modifies scheduled tasks (persistence primitive)"}

      true ->
        :ok
    end
  end

  # 10. ForEach-Object -MemberName
  defp check_foreach_member_name(cmd) do
    lower = String.downcase(cmd)

    if Regex.match?(~r/\b(?:foreach-object|%|foreach)\b/, lower) and
         Regex.match?(~r/[-–—―\/]m(?:embername)?(?:\s|:)/, lower) do
      {:ask,
       "ForEach-Object -MemberName invokes methods by string name which cannot be validated"}
    else
      :ok
    end
  end

  # 11. Start-Process -Verb RunAs (privilege escalation)
  defp check_start_process_runas(cmd) do
    lower = String.downcase(cmd)

    is_start_process =
      Regex.match?(~r/\b(?:start-process|saps|start)\b/, lower)

    has_runas =
      Regex.match?(~r/[-–—―\/]v(?:erb)?(?:\s|:).*\brunas\b/, lower) or
        Regex.match?(~r/\brunas\b/, lower)

    if is_start_process and has_runas do
      {:ask, "Command requests elevated privileges"}
    else
      :ok
    end
  end

  # 12. Dangerous script block cmdlets
  @dangerous_script_block_cmdlets ~w[
    invoke-command icm start-job start-threadjob
    register-scheduledjob register-engineevent
    register-objectevent register-wmievent
    invoke-parallel foreach-parallel
  ]

  defp check_dangerous_script_block_cmdlets(cmd) do
    lower = String.downcase(cmd)

    # Only flag when a script block { } is also present
    has_script_block = Regex.match?(~r/\{[^}]*\}/, cmd)

    if has_script_block do
      matching =
        Enum.find(@dangerous_script_block_cmdlets, fn c ->
          Regex.match?(~r/\b#{c}\b/, lower)
        end)

      if matching do
        {:ask,
         "Command contains script block with dangerous cmdlet (#{matching}) that may execute arbitrary code"}
      else
        :ok
      end
    else
      :ok
    end
  end

  # 13. WMI/CIM process spawning
  @wmi_spawn_cmdlets ~w[invoke-wmimethod iwmi invoke-cimmethod]

  defp check_wmi_process_spawn(cmd) do
    lower = String.downcase(cmd)

    matching = Enum.find(@wmi_spawn_cmdlets, fn c -> Regex.match?(~r/\b#{c}\b/, lower) end)

    if matching do
      {:ask, "#{matching} can spawn arbitrary processes via WMI/CIM (Win32_Process Create)"}
    else
      :ok
    end
  end

  # 14. Module loading
  @module_loading_cmdlets ~w[
    import-module ipmo install-module save-module update-module
    find-module publish-module uninstall-module
    install-script save-script update-script find-script
  ]

  defp check_module_loading(cmd) do
    lower = String.downcase(cmd)

    matching =
      Enum.find(@module_loading_cmdlets, fn c -> Regex.match?(~r/\b#{c}\b/, lower) end)

    if matching do
      {:ask,
       "Command loads, installs, or downloads a PowerShell module or script, which can execute arbitrary code"}
    else
      :ok
    end
  end

  # 15. Runtime state manipulation (alias/variable poisoning)
  @runtime_state_cmdlets ~w[set-alias sal new-alias nal set-variable sv new-variable nv]

  defp check_runtime_state_manipulation(cmd) do
    lower = String.downcase(cmd)

    # Strip module qualifier (e.g. Microsoft.PowerShell.Utility\Set-Alias)
    normalized =
      Regex.replace(~r/[A-Za-z0-9_.]+\\/, lower, "")

    matching =
      Enum.find(@runtime_state_cmdlets, fn c -> Regex.match?(~r/\b#{c}\b/, normalized) end)

    if matching do
      {:ask,
       "Command creates or modifies an alias or variable that can affect future command resolution"}
    else
      :ok
    end
  end

  # 16. Environment variable writes
  @env_write_cmdlets ~w[set-item si new-item ni remove-item ri clear-item cli set-content add-content ac]

  defp check_env_var_write(cmd) do
    lower = String.downcase(cmd)
    has_env_scope = Regex.match?(~r/\benv:/, lower)

    if has_env_scope do
      matching = Enum.find(@env_write_cmdlets, fn c -> Regex.match?(~r/\b#{c}\b/, lower) end)

      # Also check assignment to $env:NAME
      has_assignment = Regex.match?(~r/\$env:[A-Za-z_][A-Za-z0-9_]*\s*=/, cmd)

      if matching || has_assignment do
        {:ask, "Command modifies environment variables"}
      else
        :ok
      end
    else
      :ok
    end
  end

  # 17. Subexpressions $(...) — can hide command execution
  defp check_subexpressions(cmd) do
    if Regex.match?(~r/\$\(/, cmd) do
      {:ask, "Command contains subexpressions $()"}
    else
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Read-only detection (mirrors readOnlyValidation.ts isReadOnlyCommand)
  # ---------------------------------------------------------------------------

  @doc """
  Return `true` when the command consists entirely of read-only cmdlets and
  their safe aliases.  A single write cmdlet anywhere makes the whole command
  write-only (conservative).
  """
  @spec is_read_only_command?(String.t()) :: boolean()
  def is_read_only_command?(command) when is_binary(command) do
    # A command is read-only only if ALL base verbs are in the allowlist.
    # Split on statement separators and pipe segments, extract the first token.
    segments =
      command
      |> String.split(~r/\s*[;|]\s*/, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    Enum.all?(segments, fn segment ->
      base = segment |> String.split(~r/\s+/) |> List.first("") |> String.downcase()
      resolved = Map.get(@read_only_aliases, base, base)
      MapSet.member?(@read_only_cmdlets, resolved)
    end)
  end

  def is_read_only_command?(_), do: false

  # ---------------------------------------------------------------------------
  # Sleep-blocking guard (mirrors detectBlockedSleepPattern)
  # ---------------------------------------------------------------------------

  @doc """
  Returns `nil` when the command is safe, or an error message string when
  a blocked sleep pattern is detected (standalone `Start-Sleep` with ≥ 2
  seconds as the first pipeline stage).
  """
  @spec detect_blocked_sleep(String.t()) :: String.t() | nil
  def detect_blocked_sleep(command) when is_binary(command) do
    # Only examine the first statement.
    first = command |> String.trim() |> String.split(~r/[;|&\r\n]/) |> List.first("") |> String.trim()

    case Regex.run(~r/^(?:start-sleep|sleep)(?:\s+-s(?:econds)?)?\s+(\d+)\s*$/i, first) do
      [_, secs_str] ->
        secs = String.to_integer(secs_str)

        if secs >= 2 do
          rest =
            command
            |> String.trim()
            |> String.slice(String.length(first)..-1//1)
            |> String.replace(~r/^[\s;|&]+/, "")

          if rest != "",
            do: "Start-Sleep #{secs} followed by: #{rest}",
            else: "standalone Start-Sleep #{secs}"
        else
          nil
        end

      _ ->
        nil
    end
  end

  def detect_blocked_sleep(_), do: nil

  # ---------------------------------------------------------------------------
  # PowerShell availability check
  # ---------------------------------------------------------------------------

  @doc "Return true when pwsh or powershell.exe is available in PATH."
  @spec powershell_available?() :: boolean()
  def powershell_available? do
    executables =
      case :os.type() do
        {:win32, _} -> ["pwsh.exe", "powershell.exe"]
        _ -> ["pwsh", "powershell"]
      end

    Enum.any?(executables, fn exe ->
      case System.find_executable(exe) do
        nil -> false
        _ -> true
      end
    end)
  end

  @doc "Return the path to the best available PowerShell executable."
  @spec find_powershell_path() :: {:ok, String.t()} | {:error, String.t()}
  def find_powershell_path do
    executables =
      case :os.type() do
        {:win32, _} -> ["pwsh.exe", "powershell.exe"]
        _ -> ["pwsh", "powershell"]
      end

    case Enum.find_value(executables, fn exe -> System.find_executable(exe) end) do
      nil ->
        {:error,
         "PowerShell not found in PATH. Install PowerShell 7+ from https://aka.ms/powershell"}

      path ->
        {:ok, path}
    end
  end

  # ---------------------------------------------------------------------------
  # Private execution helpers
  # ---------------------------------------------------------------------------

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
    explicit = Map.get(params, "working_directory") || Map.get(params, :working_directory)

    if is_binary(explicit) and explicit != "" do
      explicit
    else
      Map.get(context, :working_directory, File.cwd!())
    end
  end

  defp validate_cwd(cwd, context) do
    session_cwd =
      Map.get(context, :working_directory, File.cwd!()) |> Path.expand()

    additional_dirs =
      context
      |> get_in([:tool_permission_context, :additional_working_directories])
      |> case do
        dirs when is_map(dirs) -> Map.keys(dirs) |> Enum.map(&Path.expand/1)
        _ -> []
      end

    allowed_roots = [session_cwd | additional_dirs]
    expanded = Path.expand(cwd)

    cond do
      not File.dir?(expanded) ->
        {:error, "Working directory does not exist: #{cwd}"}

      not Enum.any?(allowed_roots, fn root -> path_within?(root, expanded) end) ->
        {:error,
         "Working directory #{cwd} is outside the allowed working directories"}

      true ->
        {:ok, expanded}
    end
  end

  # Returns true iff child is at or below parent in the filesystem tree.
  defp path_within?(parent, child) do
    parent = String.trim_trailing(parent, "/")
    child_norm = String.trim_trailing(child, "/")
    child_norm == parent or String.starts_with?(child_norm, parent <> "/")
  end

  defp check_security_for_execute(command) do
    case security_check(command) do
      :ok -> :ok
      {:ask, reason} -> {:error, "Command blocked by security policy: #{reason}"}
    end
  end

  defp run_powershell(command, cwd, timeout_ms) do
    case find_powershell_path() do
      {:error, reason} ->
        {:error, reason}

      {:ok, ps_path} ->
        # Pass the command as a list argument — never interpolated into a shell
        # string — to prevent command injection via special characters.
        # stderr is merged into stdout (stderr_to_stdout: true) for both
        # powershell.exe (PS 5.1) and pwsh (7+), avoiding any inline redirect
        # that would require unsafe string construction.
        args = ["-NonInteractive", "-NoProfile", "-Command", command]

        task =
          Task.async(fn ->
            System.cmd(
              ps_path,
              args,
              cd: cwd,
              stderr_to_stdout: true,
              env: build_env(cwd)
            )
          end)

        case Task.yield(task, timeout_ms) do
          {:ok, {output, exit_code}} ->
            format_result(output, "", exit_code)

          nil ->
            Task.shutdown(task, :brutal_kill)

            {:error,
             "Command timed out after #{timeout_ms}ms. " <>
               "Consider using a shorter command or increasing the timeout parameter."}

          {:exit, reason} ->
            {:error, "Command process exited unexpectedly: #{inspect(reason)}"}
        end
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

    {:ok, ClaudeCode.Tool.ok_result(stdout_out <> stderr_out <> exit_note)}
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

  defp unique_id do
    :erlang.unique_integer([:positive]) |> Integer.to_string()
  end

  # ---------------------------------------------------------------------------
  # Destructive command warning (ported from destructiveCommandWarning.ts)
  # ---------------------------------------------------------------------------

  @doc """
  Returns a human-readable warning when the command matches a known destructive
  pattern, or `nil` when the command appears non-destructive.

  This is purely informational — it does not affect permission logic.
  Mirrors the TypeScript `getDestructiveCommandWarning`.
  """
  @spec destructive_command_warning(String.t()) :: String.t() | nil
  def destructive_command_warning(command) when is_binary(command) do
    destructive_patterns()
    |> Enum.find_value(fn {pattern, warning} ->
      if Regex.match?(pattern, command), do: warning, else: nil
    end)
  end

  def destructive_command_warning(_), do: nil

  defp destructive_patterns do
    [
      # Remove-Item -Recurse -Force (both orderings)
      {~r/(?:^|[|;&\n({])\s*(?:Remove-Item|rm|del|rd|rmdir|ri)\b[^|;&\n}]*-Recurse\b[^|;&\n}]*-Force\b/i,
       "Note: may recursively force-remove files"},
      {~r/(?:^|[|;&\n({])\s*(?:Remove-Item|rm|del|rd|rmdir|ri)\b[^|;&\n}]*-Force\b[^|;&\n}]*-Recurse\b/i,
       "Note: may recursively force-remove files"},
      {~r/(?:^|[|;&\n({])\s*(?:Remove-Item|rm|del|rd|rmdir|ri)\b[^|;&\n}]*-Recurse\b/i,
       "Note: may recursively remove files"},
      {~r/(?:^|[|;&\n({])\s*(?:Remove-Item|rm|del|rd|rmdir|ri)\b[^|;&\n}]*-Force\b/i,
       "Note: may force-remove files"},
      # Clear-Content on broad paths
      {~r/\bClear-Content\b[^|;&\n]*\*/i, "Note: may clear content of multiple files"},
      # Format-Volume / Clear-Disk
      {~r/\bFormat-Volume\b/i, "Note: may format a disk volume"},
      {~r/\bClear-Disk\b/i, "Note: may clear a disk"},
      # Git destructive ops (same patterns as BashTool)
      {~r/\bgit\s+reset\s+--hard\b/i, "Note: may discard uncommitted changes"},
      {~r/\bgit\s+push\b[^|;&\n]*\s+(?:--force|--force-with-lease|-f)\b/i,
       "Note: may overwrite remote history"},
      {~r/\bgit\s+clean\b(?![^|;&\n]*(?:-[a-zA-Z]*n|--dry-run))[^|;&\n]*-[a-zA-Z]*f/i,
       "Note: may permanently delete untracked files"},
      {~r/\bgit\s+stash\s+(?:drop|clear)\b/i, "Note: may permanently remove stashed changes"},
      # Database
      {~r/\b(?:DROP|TRUNCATE)\s+(?:TABLE|DATABASE|SCHEMA)\b/i,
       "Note: may drop or truncate database objects"},
      # System
      {~r/\bStop-Computer\b/i, "Note: will shut down the computer"},
      {~r/\bRestart-Computer\b/i, "Note: will restart the computer"},
      {~r/\bClear-RecycleBin\b/i, "Note: permanently deletes recycled files"}
    ]
  end

  # ---------------------------------------------------------------------------
  # Command exit-code semantics (ported from commandSemantics.ts)
  # ---------------------------------------------------------------------------

  @doc """
  Interpret the result of a PowerShell command according to known exit-code
  semantics for external executables invoked from PowerShell.

  Returns `{is_error, message_or_nil}`.

  - `grep` / `rg` / `findstr`: exit code 1 means "no matches", not an error.
  - `robocopy`: exit codes 0-7 are success (bitfield); 8+ are failures.
  - Everything else: only exit code 0 is success.

  Mirrors the TypeScript `interpretCommandResult` helper.
  """
  @spec interpret_command_result(String.t(), integer(), String.t(), String.t()) ::
          {boolean(), String.t() | nil}
  def interpret_command_result(command, exit_code, _stdout, _stderr)
      when is_binary(command) and is_integer(exit_code) do
    base_cmd = heuristically_extract_base_command(command)

    case base_cmd do
      cmd when cmd in ["grep", "rg", "findstr"] ->
        {exit_code >= 2, if(exit_code == 1, do: "No matches found", else: nil)}

      "robocopy" ->
        is_error = exit_code >= 8

        message =
          cond do
            exit_code == 0 -> "No files copied (already in sync)"
            exit_code in 1..7 ->
              if band(exit_code, 1) == 1,
                do: "Files copied successfully",
                else: "Robocopy completed (no errors)"
            true -> nil
          end

        {is_error, message}

      _ ->
        {exit_code != 0,
         if(exit_code != 0, do: "Command failed with exit code #{exit_code}", else: nil)}
    end
  end

  def interpret_command_result(_cmd, exit_code, _stdout, _stderr) do
    {exit_code != 0, nil}
  end

  # Extract the base executable name from a pipeline command string.
  # Takes the last pipeline segment (which determines exit code) and strips
  # path, call operators, and .exe suffix.
  defp heuristically_extract_base_command(command) do
    segments =
      command
      |> String.split(~r/[;|]/)
      |> Enum.reject(&(String.trim(&1) == ""))

    last = List.last(segments) || command
    extract_base_command(last)
  end

  defp extract_base_command(segment) do
    # Strip leading call operators: & or .
    stripped = Regex.replace(~r/^\s*[&.]\s+/, String.trim(segment), "")
    first_token = stripped |> String.split(~r/\s+/) |> List.first("") |> String.replace(~r/^["']|["']$/, "")
    # Strip path separators
    basename = first_token |> String.split(~r/[\/\\]/) |> List.last() || first_token
    # Strip .exe suffix (case-insensitive)
    basename |> String.downcase() |> String.replace_suffix(".exe", "")
  end

  # ---------------------------------------------------------------------------
  # PowerShell Constrained Language Mode (CLM) type allowlist
  # Ported from clmTypes.ts — used by the security analyser (AST-based checks)
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when `type_name` (from the PowerShell AST TypeName field) is in
  Microsoft's Constrained Language Mode allowlist.

  Types NOT in this set trigger an `:ask` permission result because they access
  system APIs that CLM blocks in untrusted code (reflection, process spawning,
  COM, named pipes, P/Invoke, WMI/AD network binds, etc.).

  The allowlist is stored as a MapSet of lowercased names. Both short accelerator
  names (e.g. `"int"`) and fully-qualified .NET names (e.g. `"system.int32"`)
  are included because the PowerShell AST may emit either form.

  Intentionally omitted (security removals vs. Microsoft's official list):
  - `adsi`, `adsisearcher` — LDAP network bind on cast
  - `wmi`, `wmiclass`, `wmisearcher`, `cimsession` — remote WMI/CIM network bind
  """
  @spec clm_allowed_type?(String.t()) :: boolean()
  def clm_allowed_type?(type_name) when is_binary(type_name) do
    MapSet.member?(clm_allowed_types(), normalize_type_name(type_name))
  end

  def clm_allowed_type?(_), do: false

  @doc """
  Normalise a type name from the PowerShell AST: lowercase, strip array suffix
  `[]`, and strip generic argument brackets `[...]`.
  """
  @spec normalize_type_name(String.t()) :: String.t()
  def normalize_type_name(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/\[\]$/, "")
    |> String.replace(~r/\[.*\]$/, "")
    |> String.trim()
  end

  def normalize_type_name(_), do: ""

  # The CLM allowlist — built once as a module-level MapSet.
  # Entries mirror clmTypes.ts with the same security removals noted above.
  defp clm_allowed_types do
    ~w[
      alias allowemptycollection allowemptystring allownull
      argumentcompleter argumentcompletions array bigint bool byte char
      cimclass cimconverter ciminstance cimtype cmdletbinding cultureinfo
      datetime decimal double dsclocalconfigurationmanager dscproperty
      dscresource experimentaction experimental experimentalfeature
      float guid hashtable int int16 int32 int64 ipaddress ipendpoint
      long mailaddress norunspaceaffinity nullstring objectsecurity
      ordered outputtype parameter physicaladdress pscredential
      pscustomobject psdefaultvalue pslistmodifier psobject
      psprimitivedictionary pstypenameattribute ref regex sbyte
      securestring semver short single string supportswildcards switch
      timespan uint uint16 uint32 uint64 ulong uri ushort validatecount
      validatedrive validatelength validatenotnull validatenotnullorempty
      validatenotnullorwhitespace validatepattern validaterange
      validatescript validateset validatetrusteddata validateuserdrive
      version void wildcardpattern x500distinguishedname x509certificate
      xml object
      system.array system.boolean system.byte system.char system.datetime
      system.decimal system.double system.guid system.int16 system.int32
      system.int64 system.numerics.biginteger system.sbyte system.single
      system.string system.timespan system.uint16 system.uint32 system.uint64
      system.uri system.version system.void system.collections.hashtable
      system.text.regularexpressions.regex system.globalization.cultureinfo
      system.net.ipaddress system.net.ipendpoint system.net.mail.mailaddress
      system.net.networkinformation.physicaladdress system.security.securestring
      system.security.cryptography.x509certificates.x509certificate
      system.security.cryptography.x509certificates.x500distinguishedname
      system.xml.xmldocument
      system.management.automation.pscredential
      system.management.automation.pscustomobject
      system.management.automation.pslistmodifier
      system.management.automation.psobject
      system.management.automation.psprimitivedictionary
      system.management.automation.psreference
      system.management.automation.semanticversion
      system.management.automation.switchparameter
      system.management.automation.wildcardpattern
      system.management.automation.language.nullstring
      microsoft.management.infrastructure.cimclass
      microsoft.management.infrastructure.cimconverter
      microsoft.management.infrastructure.ciminstance
      microsoft.management.infrastructure.cimtype
      system.collections.specialized.ordereddictionary
      system.security.accesscontrol.objectsecurity
      system.object
      microsoft.powershell.commands.modulespecification
    ]
    |> MapSet.new()
  end

  # ---------------------------------------------------------------------------
  # Common parameters (ported from commonParameters.ts)
  # ---------------------------------------------------------------------------

  @doc """
  The set of PowerShell common parameters available on all cmdlets via
  `[CmdletBinding()]`.  Stored lowercase with leading dash as they appear
  on the command line.

  Used by the permission checker to merge into per-cmdlet known-parameter
  sets so that common params like `-ErrorAction`, `-Verbose`, etc. never
  falsely trigger an "unknown parameter" warning.
  """
  @spec common_parameters() :: MapSet.t(String.t())
  def common_parameters, do: @common_parameters_set

  @common_switches ["-verbose", "-debug"]
  @common_value_params [
    "-erroraction",
    "-warningaction",
    "-informationaction",
    "-progressaction",
    "-errorvariable",
    "-warningvariable",
    "-informationvariable",
    "-outvariable",
    "-outbuffer",
    "-pipelinevariable"
  ]
  @common_parameters_set MapSet.new(@common_switches ++ @common_value_params)
end
