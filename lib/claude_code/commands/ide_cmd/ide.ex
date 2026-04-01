defmodule ClaudeCode.Commands.IDE do
  @moduledoc """
  `/ide` — manage IDE integrations and show connection status.

  Ported from:
    src/commands/ide/index.ts
    src/commands/ide/ide.tsx

  ## Sub-commands

    /ide            Show IDE connection status and picker
    /ide open       Open the current project/worktree in the connected IDE

  ## Detection

  The command relies on `ClaudeCode.Utils.IDE` to discover lock files in
  `~/.claude/ide/`. Each lock file describes a running IDE instance (port,
  PID, workspace folders, auth token).

  Available IDEs are those with a live PID whose workspace folders overlap
  the current working directory. Unavailable IDEs are running but their
  workspace folders don't match.

  ## Connection flow

  The Elixir port replaces the React/Ink UI with a text-based result:

  1. Call `detect_all_ides/1` to get available + unavailable IDE lists.
  2. If `/ide open` is requested:
     - Filter to valid IDEs.
     - If none found, return an informational message.
     - If one found, attempt to open the project directory via CLI.
     - If multiple found, return the list for the caller to present a picker.
  3. Otherwise, return a formatted status summary.

  ## MCP integration

  When the user selects an IDE, `build_mcp_config/1` returns the MCP server
  config map that callers should merge into the dynamic MCP config under the
  `"ide"` key. This mirrors `handleSelectIDE` in the TS component which
  calls `onChangeDynamicMcpConfig` with a `ws-ide` or `sse-ide` entry.

  ## Analytics

  The command logs the `tengu_ext_ide_command` event on execution, matching
  the TS `logEvent('tengu_ext_ide_command', {})` call.
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # Connection timeout in milliseconds — slightly longer than the 30 s MCP
  # connection timeout. Matches TS IDE_CONNECTION_TIMEOUT_MS = 35000.
  @connection_timeout_ms 35_000

  @ide_lock_dir_name "ide"

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: "ide"

  @spec description() :: String.t()
  def description, do: "Manage IDE integrations and show status"

  @doc "Argument hint shown in help."
  @spec argument_hint() :: String.t()
  def argument_hint, do: "[open]"

  # ── Types ─────────────────────────────────────────────────────────────────

  @type ide_info :: %{
          name: String.t(),
          port: non_neg_integer(),
          workspace_folders: [String.t()],
          url: String.t(),
          is_valid: boolean(),
          auth_token: String.t() | nil,
          ide_running_in_windows: boolean()
        }

  @type ide_result ::
          {:status, %{available: [ide_info()], unavailable: [ide_info()], current_url: String.t() | nil}}
          | {:open_result, String.t()}
          | {:select_ide, [ide_info()]}

  # ── Execution ─────────────────────────────────────────────────────────────

  @doc """
  Execute the /ide command.

  - With no args or empty args: return status + available IDE list.
  - With `"open"` arg: try to open the project in a detected IDE.

  Returns `{:ok, ide_result()}`.
  """
  @spec call(String.t() | nil, map()) :: {:ok, ide_result()} | {:error, String.t()}
  def call(args \\ nil, context \\ %{}) do
    Analytics.log_event("tengu_ext_ide_command", %{})

    normalized = if args, do: String.trim(args), else: ""

    if normalized == "open" do
      handle_open(context)
    else
      handle_status(context)
    end
  end

  # ── /ide (status) ─────────────────────────────────────────────────────────

  @spec handle_status(map()) :: {:ok, ide_result()}
  defp handle_status(context) do
    cwd = Map.get(context, :cwd, File.cwd!())
    %{available: available, unavailable: unavailable} = detect_all_ides(cwd)
    current_url = get_current_ide_url(context)

    {:ok, {:status, %{available: available, unavailable: unavailable, current_url: current_url}}}
  end

  @doc """
  Format an IDE status result as a human-readable string.

  Used when the command runs in non-interactive (print) mode.
  """
  @spec format_status(%{available: [ide_info()], unavailable: [ide_info()], current_url: String.t() | nil}) :: String.t()
  def format_status(%{available: available, unavailable: unavailable, current_url: current_url}) do
    lines =
      if available == [] and unavailable == [] do
        no_ide_message()
      else
        connected_lines(available, current_url) ++
          available_ide_lines(available, current_url) ++
          vscode_warning_lines(available) ++
          unavailable_ide_lines(unavailable) ++
          auto_connect_tip_lines(available)
      end

    Enum.join(lines, "\n")
  end

  # ── /ide open ─────────────────────────────────────────────────────────────

  @spec handle_open(map()) :: {:ok, ide_result()}
  defp handle_open(context) do
    cwd = Map.get(context, :cwd, File.cwd!())
    worktree_path = Map.get(context, :worktree_path)
    target_path = worktree_path || cwd
    is_worktree = worktree_path != nil

    %{available: available} = detect_all_ides(cwd)

    case available do
      [] ->
        {:ok, {:open_result, "No IDEs with Claude Code extension detected."}}

      [single_ide] ->
        message = open_project_in_ide(single_ide, target_path, is_worktree)
        {:ok, {:open_result, message}}

      multiple ->
        # Return the list for the caller to present a selection UI
        {:ok, {:select_ide, multiple}}
    end
  end

  @spec open_project_in_ide(ide_info(), String.t(), boolean()) :: String.t()
  defp open_project_in_ide(ide, target_path, is_worktree) do
    context_label = if is_worktree, do: "worktree", else: "project"
    lower = String.downcase(ide.name)

    is_vscode_family =
      String.contains?(lower, "vscode") or
        String.contains?(lower, "cursor") or
        String.contains?(lower, "windsurf") or
        String.contains?(lower, "visual studio code")

    if is_vscode_family do
      case System.cmd("code", [target_path], stderr_to_stdout: true) do
        {_, 0} ->
          "Opened #{context_label} in #{ide.name}"

        _ ->
          "Failed to open in #{ide.name}. Try opening manually: #{target_path}"
      end
    else
      "Please open the #{context_label} manually in #{ide.name}: #{target_path}"
    end
  rescue
    _ ->
      "Please open the #{if is_worktree, do: "worktree", else: "project"} manually in #{ide.name}: #{target_path}"
  end

  # ── IDE detection ──────────────────────────────────────────────────────────

  @doc """
  Scan all IDE lock files and split into available vs unavailable relative to cwd.

  Available: PID alive + workspace overlaps cwd.
  Unavailable: PID alive + workspace does NOT overlap cwd.
  """
  @spec detect_all_ides(String.t()) :: %{available: [ide_info()], unavailable: [ide_info()]}
  def detect_all_ides(cwd \\ ".") do
    expanded_cwd = Path.expand(cwd)
    lock_dir = ide_lock_dir()

    all_live =
      case File.ls(lock_dir) do
        {:error, _} ->
          []

        {:ok, files} ->
          files
          |> Enum.filter(&String.ends_with?(&1, ".lock"))
          |> Enum.map(fn file ->
            path = Path.join(lock_dir, file)
            port = port_from_filename(file)
            read_lock_file(path, port)
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.filter(&pid_alive?(&1.pid))
      end

    available =
      all_live
      |> Enum.filter(&workspace_overlaps?(&1.workspace_folders, expanded_cwd))
      |> Enum.sort_by(&workspace_depth(&1.workspace_folders, expanded_cwd), :desc)
      |> Enum.map(&lock_to_ide_info/1)

    unavailable =
      all_live
      |> Enum.reject(&workspace_overlaps?(&1.workspace_folders, expanded_cwd))
      |> Enum.map(&lock_to_ide_info/1)

    %{available: available, unavailable: unavailable}
  end

  # ── MCP config helpers ─────────────────────────────────────────────────────

  @doc """
  Build the MCP server config entry for connecting to an IDE.

  Returns a map suitable for merging into the dynamic MCP config under the
  `"ide"` key. Mirrors the TS `handleSelectIDE` logic:

  ```typescript
  newConfig.ide = {
    type: url.startsWith('ws:') ? 'ws-ide' : 'sse-ide',
    url: url,
    ideName: selectedIDE.name,
    authToken: selectedIDE.authToken,
    ideRunningInWindows: selectedIDE.ideRunningInWindows,
    scope: 'dynamic'
  }
  ```
  """
  @spec build_mcp_config(ide_info()) :: map()
  def build_mcp_config(ide) do
    transport_type =
      if String.starts_with?(ide.url, "ws:"), do: "ws-ide", else: "sse-ide"

    %{
      type: transport_type,
      url: ide.url,
      ide_name: ide.name,
      auth_token: ide.auth_token,
      ide_running_in_windows: ide.ide_running_in_windows,
      scope: "dynamic"
    }
  end

  @doc "Connection timeout in milliseconds."
  @spec connection_timeout_ms() :: non_neg_integer()
  def connection_timeout_ms, do: @connection_timeout_ms

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec ide_lock_dir() :: String.t()
  defp ide_lock_dir do
    config_home =
      System.get_env("CLAUDE_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".claude")

    Path.join(config_home, @ide_lock_dir_name)
  end

  @spec port_from_filename(String.t()) :: non_neg_integer() | nil
  defp port_from_filename(filename) do
    base = Path.rootname(filename)

    case Integer.parse(base) do
      {port, ""} -> port
      _ -> nil
    end
  end

  @spec read_lock_file(String.t(), non_neg_integer() | nil) :: map() | nil
  defp read_lock_file(_path, nil), do: nil

  defp read_lock_file(path, port) do
    case File.read(path) do
      {:error, _} ->
        nil

      {:ok, content} ->
        case Jason.decode(content) do
          {:error, _} ->
            nil

          {:ok, data} ->
            workspace_folders =
              Map.get(data, "workspaceFolders", [])
              |> Enum.filter(&is_binary/1)

            %{
              workspace_folders: workspace_folders,
              port: port,
              pid: Map.get(data, "pid"),
              ide_name: Map.get(data, "ideName"),
              use_web_socket: Map.get(data, "transport") == "ws",
              running_in_windows: Map.get(data, "runningInWindows", false),
              auth_token: Map.get(data, "authToken")
            }
        end
    end
  end

  @spec pid_alive?(non_neg_integer() | nil) :: boolean()
  defp pid_alive?(nil), do: true

  defp pid_alive?(pid) when is_integer(pid) do
    case System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true) do
      {_, 0} -> true
      _ -> false
    end
  end

  @spec workspace_overlaps?([String.t()], String.t()) :: boolean()
  defp workspace_overlaps?([], _cwd), do: false

  defp workspace_overlaps?(folders, cwd) do
    Enum.any?(folders, fn folder ->
      expanded = Path.expand(folder)
      String.starts_with?(cwd, expanded <> "/") or cwd == expanded
    end)
  end

  @spec workspace_depth([String.t()], String.t()) :: non_neg_integer()
  defp workspace_depth(folders, cwd) do
    folders
    |> Enum.map(fn folder ->
      expanded = Path.expand(folder)

      if String.starts_with?(cwd, expanded) do
        expanded |> Path.split() |> length()
      else
        0
      end
    end)
    |> Enum.max(fn -> 0 end)
  end

  @spec lock_to_ide_info(map()) :: ide_info()
  defp lock_to_ide_info(info) do
    scheme = if info.use_web_socket, do: "ws", else: "http"
    url = "#{scheme}://localhost:#{info.port}"

    %{
      name: info.ide_name || "Unknown IDE",
      port: info.port,
      workspace_folders: info.workspace_folders,
      url: url,
      is_valid: true,
      auth_token: info.auth_token,
      ide_running_in_windows: info.running_in_windows
    }
  end

  @spec get_current_ide_url(map()) :: String.t() | nil
  defp get_current_ide_url(context) do
    dynamic_mcp = Map.get(context, :dynamic_mcp_config, %{})

    config = Map.get(dynamic_mcp, "ide") || Map.get(dynamic_mcp, :ide)

    case config do
      nil ->
        nil

      %{} = c ->
        type = Map.get(c, :type) || Map.get(c, "type")

        if type in ["sse-ide", "ws-ide"] do
          Map.get(c, :url) || Map.get(c, "url")
        else
          nil
        end
    end
  end

  # ── Format helpers ──────────────────────────────────────────────────────────

  @spec no_ide_message() :: [String.t()]
  defp no_ide_message do
    msg =
      if ide_running_in_jetbrains_terminal?() do
        "No available IDEs detected. Please install the plugin and restart your IDE:\nhttps://docs.claude.com/s/claude-code-jetbrains"
      else
        "No available IDEs detected. Make sure your IDE has the Claude Code extension or plugin installed and is running."
      end

    [msg]
  end

  @spec connected_lines([ide_info()], String.t() | nil) :: [String.t()]
  defp connected_lines(available, nil) do
    if available == [], do: [], else: ["Not connected to any IDE."]
  end

  defp connected_lines(available, current_url) do
    matched = Enum.find(available, fn ide -> ide.url == current_url end)
    name = if matched, do: matched.name, else: "unknown"
    ["Connected: #{name} (#{current_url})"]
  end

  @spec available_ide_lines([ide_info()], String.t() | nil) :: [String.t()]
  defp available_ide_lines([], _current_url), do: []

  defp available_ide_lines(available, current_url) do
    ["", "Available IDEs:"] ++
      Enum.map(available, fn ide ->
        selected = if ide.url == current_url, do: " [connected]", else: ""
        "  • #{ide.name} (port #{ide.port})#{selected}"
      end)
  end

  @spec vscode_warning_lines([ide_info()]) :: [String.t()]
  defp vscode_warning_lines(available) do
    has_vscode =
      Enum.any?(available, fn ide ->
        lower = String.downcase(ide.name)
        lower in ["vs code", "vscode", "visual studio code"]
      end)

    if has_vscode do
      ["", "Note: Only one Claude Code instance can be connected to VS Code at a time."]
    else
      []
    end
  end

  @spec unavailable_ide_lines([ide_info()]) :: [String.t()]
  defp unavailable_ide_lines([]), do: []

  defp unavailable_ide_lines(unavailable) do
    [
      "",
      "Found #{length(unavailable)} other running IDE(s). However, their workspace/project directories do not match the current cwd."
    ] ++
      Enum.map(unavailable, fn ide ->
        folders = Enum.join(ide.workspace_folders, ", ")
        "  • #{ide.name}: #{folders}"
      end)
  end

  @spec auto_connect_tip_lines([ide_info()]) :: [String.t()]
  defp auto_connect_tip_lines(available) do
    if available != [] and not in_supported_terminal?() do
      ["", "Tip: You can enable auto-connect to IDE in /config or with the --ide flag"]
    else
      []
    end
  end

  @spec ide_running_in_jetbrains_terminal?() :: boolean()
  defp ide_running_in_jetbrains_terminal? do
    System.get_env("TERMINAL_EMULATOR") == "JetBrains-JediTerm"
  end

  @spec in_supported_terminal?() :: boolean()
  defp in_supported_terminal? do
    term_program = String.downcase(System.get_env("TERM_PROGRAM", ""))
    term_program in ["vscode", "cursor", "windsurf"] or ide_running_in_jetbrains_terminal?()
  end
end
