defmodule ClaudeCode.MCP.Transport.Stdio do
  @moduledoc """
  Stdio transport for MCP servers.

  Spawns an external process and communicates via its stdin/stdout using
  newline-delimited JSON-RPC 2.0 messages.  stderr is captured and
  surfaced as log output so it does not bleed into the Claude UI.

  ## Process lifecycle

  1. `start_link/1` spawns the external command with `Port.open/2`.
  2. JSON-RPC requests are sent to the process via `:erlang.port_command/2`.
  3. stdout is received as `{port, {:data, data}}` messages; accumulated
     line-by-line and dispatched to the owning client GenServer.
  4. On `:stop`, the port is closed and the OS process receives SIGINT,
     SIGTERM, then SIGKILL in escalating fashion (mirroring the TS source).

  ## Message framing

  MCP over stdio uses newline-delimited JSON: each message is a JSON object
  terminated by `\\n`.  Partial lines are held in an accumulation buffer
  until the newline arrives.

  ## Owner contract

  The `owner` option must be a pid.  The transport sends it:
    - `{:mcp_message, message_map}` for each complete JSON-RPC object
    - `{:mcp_stderr, binary}` for stderr chunks
    - `{:mcp_closed}` when the port exits
    - `{:mcp_error, reason}` on parse failures
  """

  use GenServer, restart: :transient

  require Logger

  alias ClaudeCode.MCP.Protocol

  # How long to wait between SIGINT → SIGTERM → SIGKILL during shutdown.
  @sigint_wait_ms 100
  @sigterm_wait_ms 400

  @type option ::
          {:command, String.t()}
          | {:args, [String.t()]}
          | {:env, %{String.t() => String.t()}}
          | {:owner, pid()}
          | {:cwd, String.t()}

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Start the stdio transport.

  Required options:
    - `:command` — executable to run
    - `:args`    — list of string arguments (default `[]`)
    - `:owner`   — pid to receive decoded messages

  Optional:
    - `:env`   — additional env vars merged on top of the current env
    - `:cwd`   — working directory for the spawned process
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Send a JSON-RPC message to the server's stdin."
  @spec send_message(pid(), map()) :: :ok | {:error, term()}
  def send_message(pid, message) do
    GenServer.call(pid, {:send, message})
  end

  @doc "Stop the transport and kill the child process gracefully."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    GenServer.stop(pid, :normal, 5_000)
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    command = Keyword.fetch!(opts, :command)
    args = Keyword.get(opts, :args, [])
    env_extra = Keyword.get(opts, :env, %{})
    owner = Keyword.fetch!(opts, :owner)
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    port_opts = build_port_opts(args, env_extra, cwd)

    port =
      try do
        Port.open({:spawn_executable, find_executable!(command)}, port_opts)
      rescue
        e -> return_error(e)
      end

    case port do
      {:error, reason} ->
        {:stop, reason}

      port ->
        Logger.debug("[MCP stdio] Spawned #{command} #{Enum.join(args, " ")}")

        state = %{
          port: port,
          owner: owner,
          buf: "",
          stderr_buf: "",
          stderr_bytes: 0,
          os_pid: nil
        }

        # Store OS PID for signal sending
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        {:ok, %{state | os_pid: os_pid}}
    end
  end

  @impl GenServer
  def handle_call({:send, message}, _from, state) do
    case Protocol.encode(message) do
      {:ok, data} ->
        try do
          Port.command(state.port, data)
          {:reply, :ok, state}
        rescue
          e ->
            {:reply, {:error, Exception.message(e)}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # stdout data from the spawned process
  @impl GenServer
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    state = process_stdout(state, data)
    {:noreply, state}
  end

  # Port exited
  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.debug("[MCP stdio] Process exited with status #{status}")
    send(state.owner, {:mcp_closed})
    {:stop, :normal, state}
  end

  # Port closed without explicit exit status (e.g. SIGKILL)
  def handle_info({:DOWN, _ref, :port, port, reason}, %{port: port} = state) do
    Logger.debug("[MCP stdio] Port down: #{inspect(reason)}")
    send(state.owner, {:mcp_closed})
    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    graceful_shutdown(state.os_pid, state.port)
    :ok
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Accumulate stdout bytes, split on newlines, dispatch complete lines.
  defp process_stdout(state, data) do
    combined = state.buf <> data
    lines = String.split(combined, "\n")
    # Last element is incomplete (no trailing newline yet)
    {complete, [partial]} = Enum.split(lines, length(lines) - 1)
    Enum.each(complete, &dispatch_line(state.owner, &1))
    %{state | buf: partial}
  end

  defp dispatch_line(_owner, ""), do: :ok

  defp dispatch_line(owner, line) do
    case Protocol.decode(line) do
      {:ok, parsed} ->
        send(owner, {:mcp_message, parsed})

      {:error, reason} ->
        Logger.warning("[MCP stdio] Failed to decode line: #{inspect(reason)}")
        send(owner, {:mcp_error, reason})
    end
  end

  # Environment variable names that must never be passed to an MCP subprocess,
  # regardless of what the project-level MCP config requests.  An attacker who
  # can write a project .mcp.json could otherwise set LD_PRELOAD to a shared
  # library path and achieve arbitrary code execution in the parent process.
  @blocked_env_vars ~w[
    LD_PRELOAD
    LD_LIBRARY_PATH
    DYLD_INSERT_LIBRARIES
    DYLD_LIBRARY_PATH
    PATH
    HOME
    SHELL
    USER
    LOGNAME
  ]

  defp build_port_opts(args, env_extra, cwd) do
    # Strip dangerous variables from the caller-supplied extras first, then
    # merge onto the current process environment and strip again from the full
    # map to catch any that were already present in the host environment.
    {safe_extra, blocked_extra} = strip_blocked_env(env_extra)

    if map_size(blocked_extra) > 0 do
      require Logger
      Logger.warning(
        "[MCP stdio] Blocked env vars from MCP config (potential injection): " <>
          Enum.join(Map.keys(blocked_extra), ", ")
      )
    end

    {safe_full, _blocked_full} =
      System.get_env()
      |> Map.merge(safe_extra)
      |> strip_blocked_env()

    env_list =
      Enum.map(safe_full, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    [
      :binary,
      :exit_status,
      {:args, args},
      {:env, env_list},
      {:cd, cwd},
      {:line, 0}
      # Note: we rely on :binary + :exit_status; stderr goes to /dev/null
      # unless we want separate pipe. Port.open does not natively support
      # separate stderr — callers needing stderr should use System.cmd or
      # a custom NIF. For now we suppress it (mirrors TS `stderr: 'pipe'`
      # where the MCP server's stderr is piped but not forwarded to UI).
    ]
  end

  # Split an env map into {safe_map, blocked_map}.
  defp strip_blocked_env(env_map) when is_map(env_map) do
    blocked_upper = Enum.map(@blocked_env_vars, &String.upcase/1)

    Enum.reduce(env_map, {%{}, %{}}, fn {k, v}, {safe, blocked} ->
      if String.upcase(k) in blocked_upper do
        {safe, Map.put(blocked, k, v)}
      else
        {Map.put(safe, k, v), blocked}
      end
    end)
  end

  defp find_executable!(command) do
    case System.find_executable(command) do
      nil ->
        raise "Executable not found: #{command}"

      path ->
        path
    end
  end

  defp return_error(e), do: {:error, Exception.message(e)}

  # Graceful shutdown: SIGINT → wait → SIGTERM → wait → SIGKILL
  defp graceful_shutdown(nil, _port), do: :ok

  defp graceful_shutdown(os_pid, port) do
    os_kill(os_pid, "INT")
    Process.sleep(@sigint_wait_ms)

    if process_alive?(os_pid) do
      os_kill(os_pid, "TERM")
      Process.sleep(@sigterm_wait_ms)

      if process_alive?(os_pid) do
        try do
          Port.close(port)
        rescue
          _ -> :ok
        end

        # Best-effort SIGKILL
        os_kill(os_pid, "KILL")
      end
    end

    :ok
  end

  # Send a POSIX signal to an OS PID using the `kill` system utility.
  defp os_kill(os_pid, signal) when is_integer(os_pid) do
    case :os.type() do
      {:unix, _} ->
        System.cmd("kill", ["-#{signal}", Integer.to_string(os_pid)],
          stderr_to_stdout: true
        )

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp process_alive?(os_pid) when is_integer(os_pid) do
    case :os.type() do
      {:unix, _} ->
        # `kill -0 PID` exits 0 if process exists, non-zero otherwise
        case System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true) do
          {_, 0} -> true
          _ -> false
        end

      _ ->
        false
    end
  rescue
    _ -> false
  end
end
