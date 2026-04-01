defmodule ClaudeCode.Utils.IDE do
  @moduledoc """
  IDE integration: detection, socket communication, and selection helpers.

  Ported from: src/utils/ide.ts (1,494 LOC)

  ## Supported IDEs

  VS Code-family (Cursor, Windsurf, VS Code) communicate via a lock-file +
  HTTP/WebSocket server they spawn on a random port. JetBrains IDEs (IntelliJ,
  PyCharm, WebStorm, etc.) use a similar lock-file mechanism.

  ## Lock-File Protocol

  Claude Code checks `~/.claude/ide/*.lock` files. Each file is a JSON object:

      {
        "pid": 12345,
        "port": 54321,
        "workspaceFolders": ["/path/to/project"],
        "ideName": "Cursor",
        "transport": "ws" | "sse",
        "authToken": "optional-bearer-token"
      }

  Detection walks all lock files, filters to those whose PID is still alive
  and whose workspace folders overlap the current working directory, and ranks
  by the closest (deepest) workspace match.

  ## MCP RPC

  IDE calls use the MCP JSON-RPC protocol over HTTP or WebSocket. The client
  sends `tools/call` requests to the IDE's MCP server and returns the result.
  """

  require Logger

  @ide_lock_dir_name "ide"

  @ide_types ~w(
    cursor windsurf vscode
    pycharm intellij webstorm phpstorm rubymine clion goland rider
    datagrip appcode dataspell aqua gateway fleet androidstudio
    zed unknown
  )a

  # Timeout for IDE RPC calls (ms).
  @rpc_timeout_ms 10_000

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type ide_type ::
          :cursor
          | :windsurf
          | :vscode
          | :pycharm
          | :intellij
          | :webstorm
          | :phpstorm
          | :rubymine
          | :clion
          | :goland
          | :rider
          | :datagrip
          | :appcode
          | :dataspell
          | :aqua
          | :gateway
          | :fleet
          | :androidstudio
          | :zed
          | :unknown

  @type lock_file_info :: %{
          workspace_folders: [String.t()],
          port: non_neg_integer(),
          pid: non_neg_integer() | nil,
          ide_name: String.t() | nil,
          use_web_socket: boolean(),
          running_in_windows: boolean(),
          auth_token: String.t() | nil
        }

  @type detected_ide :: %{
          name: String.t(),
          port: non_neg_integer(),
          workspace_folders: [String.t()],
          url: String.t(),
          is_valid: boolean(),
          auth_token: String.t() | nil,
          ide_running_in_windows: boolean()
        }

  # ---------------------------------------------------------------------------
  # Detection
  # ---------------------------------------------------------------------------

  @doc """
  Detect the IDE connected to the current session, if any.

  Scans lock files in `~/.claude/ide/`, filters by live PID and workspace
  overlap with `cwd`, and returns the best match (deepest workspace folder).

  Returns `{:ok, detected_ide()}` or `{:error, :not_found}`.
  """
  @spec detect_connected_ide(String.t()) ::
          {:ok, detected_ide()} | {:error, :not_found}
  def detect_connected_ide(cwd \\ ".") do
    expanded_cwd = Path.expand(cwd)
    lock_dir = ide_lock_dir()

    case File.ls(lock_dir) do
      {:error, _} ->
        {:error, :not_found}

      {:ok, files} ->
        candidates =
          files
          |> Enum.filter(&String.ends_with?(&1, ".lock"))
          |> Enum.map(fn file ->
            path = Path.join(lock_dir, file)
            port = port_from_filename(file)
            read_lock_file(path, port)
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.filter(&pid_alive?(&1.pid))
          |> Enum.filter(&workspace_overlaps?(&1.workspace_folders, expanded_cwd))
          |> Enum.sort_by(&workspace_depth(&1.workspace_folders, expanded_cwd), :desc)

        case candidates do
          [best | _] -> {:ok, lock_to_detected(best)}
          [] -> {:error, :not_found}
        end
    end
  end

  @doc """
  Return the name of the connected IDE (e.g. `"Cursor"`, `"VS Code"`), or `nil`.
  """
  @spec get_connected_ide_name(String.t()) :: String.t() | nil
  def get_connected_ide_name(cwd \\ ".") do
    case detect_connected_ide(cwd) do
      {:ok, ide} -> ide.name
      {:error, _} -> nil
    end
  end

  @doc """
  Classify a raw IDE name string into an `ide_type()` atom.
  """
  @spec classify_ide_name(String.t()) :: ide_type()
  def classify_ide_name(name) when is_binary(name) do
    lower = String.downcase(name)

    cond do
      String.contains?(lower, "cursor") -> :cursor
      String.contains?(lower, "windsurf") -> :windsurf
      String.contains?(lower, "vscode") or String.contains?(lower, "visual studio code") -> :vscode
      String.contains?(lower, "pycharm") -> :pycharm
      String.contains?(lower, "intellij") -> :intellij
      String.contains?(lower, "webstorm") -> :webstorm
      String.contains?(lower, "phpstorm") -> :phpstorm
      String.contains?(lower, "rubymine") -> :rubymine
      String.contains?(lower, "clion") -> :clion
      String.contains?(lower, "goland") -> :goland
      String.contains?(lower, "rider") -> :rider
      String.contains?(lower, "datagrip") -> :datagrip
      String.contains?(lower, "appcode") -> :appcode
      String.contains?(lower, "dataspell") -> :dataspell
      String.contains?(lower, "aqua") -> :aqua
      String.contains?(lower, "gateway") -> :gateway
      String.contains?(lower, "fleet") -> :fleet
      String.contains?(lower, "android studio") -> :androidstudio
      String.contains?(lower, "zed") -> :zed
      true -> :unknown
    end
  end

  @doc """
  Return whether `ide_type` is a JetBrains IDE.
  """
  @spec jetbrains_ide?(ide_type()) :: boolean()
  def jetbrains_ide?(type) when type in @ide_types do
    type in [
      :pycharm,
      :intellij,
      :webstorm,
      :phpstorm,
      :rubymine,
      :clion,
      :goland,
      :rider,
      :datagrip,
      :appcode,
      :dataspell,
      :aqua,
      :gateway,
      :fleet,
      :androidstudio
    ]
  end

  def jetbrains_ide?(_), do: false

  @doc """
  Return whether `ide_type` is a VS Code-family IDE.
  """
  @spec vscode_family?(ide_type()) :: boolean()
  def vscode_family?(type) when type in @ide_types do
    type in [:cursor, :windsurf, :vscode]
  end

  def vscode_family?(_), do: false

  # ---------------------------------------------------------------------------
  # RPC / socket communication
  # ---------------------------------------------------------------------------

  @doc """
  Send an RPC call to the connected IDE.

  `method` is the JSON-RPC method name (e.g. `"tools/call"`).
  `params` is a map that will be JSON-encoded as the `params` field.

  Returns `{:ok, result}` on success, `{:error, reason}` on failure.
  """
  @spec call_rpc(detected_ide(), String.t(), map()) ::
          {:ok, term()} | {:error, term()}
  def call_rpc(%{url: url, auth_token: auth_token}, method, params) do
    request = %{
      jsonrpc: "2.0",
      id: generate_request_id(),
      method: method,
      params: params
    }

    headers =
      [{"Content-Type", "application/json"}]
      |> maybe_add_auth_header(auth_token)

    body = Jason.encode!(request)

    case HTTPoison.post(url, body, headers, timeout: @rpc_timeout_ms, recv_timeout: @rpc_timeout_ms) do
      {:ok, %{status_code: code, body: resp_body}} when code in 200..299 ->
        case Jason.decode(resp_body) do
          {:ok, %{"result" => result}} -> {:ok, result}
          {:ok, %{"error" => error}} -> {:error, {:rpc_error, error}}
          {:ok, other} -> {:ok, other}
          {:error, reason} -> {:error, {:json_decode, reason}}
        end

      {:ok, %{status_code: code}} ->
        {:error, {:http_error, code}}

      {:error, reason} ->
        {:error, {:http_failed, reason}}
    end
  end

  @doc """
  Notify the IDE that a file was updated (triggers editor refresh).
  """
  @spec notify_file_updated(detected_ide(), String.t()) :: :ok
  def notify_file_updated(ide, file_path) do
    case call_rpc(ide, "file/updated", %{path: file_path}) do
      {:ok, _} -> :ok
      {:error, reason} ->
        Logger.debug("[IDE] notify_file_updated failed for #{file_path}: #{inspect(reason)}")
        :ok
    end
  end

  @doc """
  Get the current selection in the IDE editor.

  Returns `{:ok, selection}` where selection is a map with `:file`, `:range`,
  and `:content`, or `{:error, reason}`.
  """
  @spec get_selection(detected_ide()) :: {:ok, map()} | {:error, term()}
  def get_selection(ide) do
    call_rpc(ide, "editor/getSelection", %{})
  end

  @doc """
  Open a file in the connected IDE at an optional line/column.
  """
  @spec open_file(detected_ide(), String.t(), keyword()) :: :ok | {:error, term()}
  def open_file(ide, file_path, opts \\ []) do
    params =
      %{path: file_path}
      |> maybe_put(:line, Keyword.get(opts, :line))
      |> maybe_put(:column, Keyword.get(opts, :column))

    case call_rpc(ide, "editor/openFile", params) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  # ---------------------------------------------------------------------------
  # Lock-file management
  # ---------------------------------------------------------------------------

  @doc """
  Write a lock file for a new IDE session.

  Called by IDE plugins to register themselves. `port` must be unique among
  all running IDE instances on this machine.
  """
  @spec write_lock_file(non_neg_integer(), map()) :: :ok | {:error, term()}
  def write_lock_file(port, info) when is_integer(port) do
    lock_dir = ide_lock_dir()

    with :ok <- File.mkdir_p(lock_dir) do
      path = Path.join(lock_dir, "#{port}.lock")
      content = Jason.encode!(info)

      case File.write(path, content) do
        :ok ->
          File.chmod(path, 0o600)
          :ok

        error ->
          error
      end
    end
  end

  @doc """
  Remove the lock file for `port`.
  """
  @spec remove_lock_file(non_neg_integer()) :: :ok
  def remove_lock_file(port) do
    path = Path.join(ide_lock_dir(), "#{port}.lock")

    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} ->
        Logger.warning("[IDE] Failed to remove lock file #{path}: #{inspect(reason)}")
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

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

  @spec read_lock_file(String.t(), non_neg_integer() | nil) :: lock_file_info() | nil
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

  @spec lock_to_detected(lock_file_info()) :: detected_ide()
  defp lock_to_detected(info) do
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

  @spec maybe_add_auth_header([{String.t(), String.t()}], String.t() | nil) ::
          [{String.t(), String.t()}]
  defp maybe_add_auth_header(headers, nil), do: headers

  defp maybe_add_auth_header(headers, token) do
    [{"Authorization", "Bearer #{token}"} | headers]
  end

  @spec maybe_put(map(), atom(), term()) :: map()
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @spec generate_request_id() :: String.t()
  defp generate_request_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end
end
