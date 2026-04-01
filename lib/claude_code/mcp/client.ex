defmodule ClaudeCode.MCP.Client do
  @moduledoc """
  MCP client GenServer — one instance per MCP server connection.

  Handles the full lifecycle of a single MCP server connection:
    1. Opens the transport (stdio or SSE).
    2. Runs the JSON-RPC initialize handshake.
    3. Exposes `list_tools/1`, `call_tool/3`, `list_resources/1`,
       `read_resource/2` for callers.
    4. Dispatches incoming notifications (e.g. `notifications/message`) to
       the registered handler or logs them.
    5. Reconnects automatically via the manager on transport close.

  ## Transport selection

  The transport is determined by the `type` field of the server config:
    - `"stdio"` (or absent) → `ClaudeCode.MCP.Transport.Stdio`
    - `"sse"` → `ClaudeCode.MCP.Transport.SSE`
    - `"http"` → SSE transport connecting to an HTTP endpoint (same module,
       the MCP Streamable HTTP spec is SSE-compatible)

  ## Request/response correlation

  All JSON-RPC requests carry a monotonically-increasing integer `id`.
  Pending requests are tracked in a `%{id => {from, timer_ref}}` map.
  When the response arrives it is matched, the timer is cancelled, and the
  caller is replied to.

  ## Tool name normalisation

  Tool names from MCP servers are normalised to `mcp__<server>__<tool>`
  following the TS implementation in `buildMcpToolName`.

  ## Connection timeout

  Connect attempts time out after `MCP_TIMEOUT` env var ms (default 30 s),
  matching `getConnectionTimeoutMs()` in the TS source.
  """

  use GenServer

  require Logger

  alias ClaudeCode.MCP.Protocol
  alias ClaudeCode.MCP.Transport.SSE
  alias ClaudeCode.MCP.Transport.Stdio

  # 30 s default connection timeout — mirrors getConnectionTimeoutMs() in TS
  @default_connect_timeout_ms 30_000
  # 60 s per-request timeout
  @request_timeout_ms 60_000
  # Tool description cap (matches MAX_MCP_DESCRIPTION_LENGTH in TS)
  @max_description_length 2048

  defstruct [
    :name,
    :config,
    :transport,
    :transport_mod,
    :next_id,
    :pending,
    :capabilities,
    :server_info,
    :instructions,
    :status,
    :connect_ref,
    :owner
  ]

  @type config :: %{
          type: String.t() | nil,
          command: String.t() | nil,
          args: [String.t()] | nil,
          env: %{String.t() => String.t()} | nil,
          url: String.t() | nil,
          headers: %{String.t() => String.t()} | nil
        }

  @type status :: :connecting | :connected | :failed | :needs_auth | :closed

  @type server_info :: %{name: String.t(), version: String.t()}

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Start and connect an MCP client.

  Required options:
    - `:name`   — human-readable server name (used in tool prefixes)
    - `:config` — server config map (see `t:config/0`)

  Optional:
    - `:owner` — pid to receive lifecycle notifications (default: self())
    - `:cwd`   — working directory (for stdio transports)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Return current connection status."
  @spec status(pid()) :: status()
  def status(pid) do
    GenServer.call(pid, :status)
  end

  @doc "List all tools exposed by this MCP server. Returns normalised tool maps."
  @spec list_tools(pid()) :: {:ok, [map()]} | {:error, term()}
  def list_tools(pid) do
    GenServer.call(pid, :list_tools, @request_timeout_ms)
  end

  @doc """
  Invoke a tool on the MCP server.

    - `tool_name` is the **original** (unnormalised) tool name from the server.
    - `args` is a map of input parameters.
  """
  @spec call_tool(pid(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def call_tool(pid, tool_name, args) do
    GenServer.call(pid, {:call_tool, tool_name, args}, :infinity)
  end

  @doc "List resources available from this server."
  @spec list_resources(pid()) :: {:ok, [map()]} | {:error, term()}
  def list_resources(pid) do
    GenServer.call(pid, :list_resources, @request_timeout_ms)
  end

  @doc "Read a specific resource by URI."
  @spec read_resource(pid(), String.t()) :: {:ok, map()} | {:error, term()}
  def read_resource(pid, uri) do
    GenServer.call(pid, {:read_resource, uri}, @request_timeout_ms)
  end

  @doc "Return server capabilities negotiated during initialize."
  @spec capabilities(pid()) :: map() | nil
  def capabilities(pid) do
    GenServer.call(pid, :capabilities)
  end

  @doc "Return server info (name + version) if available."
  @spec server_info(pid()) :: server_info() | nil
  def server_info(pid) do
    GenServer.call(pid, :server_info)
  end

  @doc "Return server instructions if provided during initialize."
  @spec instructions(pid()) :: String.t() | nil
  def instructions(pid) do
    GenServer.call(pid, :instructions)
  end

  @doc "Stop the client and close the transport."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    GenServer.stop(pid, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    config = Keyword.fetch!(opts, :config)
    owner = Keyword.get(opts, :owner, self())
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    state = %__MODULE__{
      name: name,
      config: config,
      transport: nil,
      transport_mod: nil,
      next_id: 1,
      pending: %{},
      capabilities: nil,
      server_info: nil,
      instructions: nil,
      status: :connecting,
      connect_ref: nil,
      owner: owner
    }

    # Start the connection asynchronously so init/1 returns promptly
    {:ok, state, {:continue, {:connect, cwd}}}
  end

  @impl GenServer
  def handle_continue({:connect, cwd}, state) do
    timeout_ms = connect_timeout_ms()

    task =
      Task.async(fn ->
        start_transport(state.name, state.config, self(), cwd)
      end)

    # Use a timer to abort if transport start hangs
    timer_ref = Process.send_after(self(), {:connect_timeout, task.ref}, timeout_ms)

    {:noreply, %{state | connect_ref: {task.ref, timer_ref}}}
  end

  def handle_continue(:initialize, state) do
    case run_initialize(state) do
      {:ok, state} ->
        Logger.info("[MCP #{state.name}] Connected (#{inspect(state.capabilities)})")
        notify_owner(state.owner, {:mcp_client_connected, state.name, state})
        {:noreply, %{state | status: :connected}}

      {:error, :unauthorized} ->
        Logger.warning("[MCP #{state.name}] Authentication required")
        notify_owner(state.owner, {:mcp_client_needs_auth, state.name})
        {:noreply, %{state | status: :needs_auth}}

      {:error, reason} ->
        Logger.error("[MCP #{state.name}] Initialize failed: #{inspect(reason)}")
        notify_owner(state.owner, {:mcp_client_failed, state.name, reason})
        {:noreply, %{state | status: :failed}}
    end
  end

  # Transport started successfully — run initialize handshake
  @impl GenServer
  def handle_info({ref, {:ok, transport, transport_mod}}, state)
      when is_reference(ref) do
    {task_ref, timer_ref} = state.connect_ref || {nil, nil}

    if ref == task_ref do
      Process.cancel_timer(timer_ref)
      state = %{state | transport: transport, transport_mod: transport_mod, connect_ref: nil}
      {:noreply, state, {:continue, :initialize}}
    else
      {:noreply, state}
    end
  end

  def handle_info({ref, {:error, reason}}, state) when is_reference(ref) do
    {task_ref, timer_ref} = state.connect_ref || {nil, nil}

    if ref == task_ref do
      Process.cancel_timer(timer_ref)
      Logger.error("[MCP #{state.name}] Transport failed to start: #{inspect(reason)}")
      notify_owner(state.owner, {:mcp_client_failed, state.name, reason})
      {:noreply, %{state | status: :failed, connect_ref: nil}}
    else
      {:noreply, state}
    end
  end

  # Connection timeout
  def handle_info({:connect_timeout, ref}, state) do
    {task_ref, _} = state.connect_ref || {nil, nil}

    if ref == task_ref do
      Logger.error("[MCP #{state.name}] Connection timed out after #{connect_timeout_ms()}ms")
      notify_owner(state.owner, {:mcp_client_failed, state.name, :timeout})
      {:noreply, %{state | status: :failed, connect_ref: nil}}
    else
      {:noreply, state}
    end
  end

  # Task exit monitor (normal exit, not result)
  def handle_info({:DOWN, _ref, :process, _pid, :normal}, state), do: {:noreply, state}

  def handle_info({:DOWN, _ref, :process, _pid, reason}, state) do
    Logger.error("[MCP #{state.name}] Transport task died: #{inspect(reason)}")
    {:noreply, state}
  end

  # Decoded JSON-RPC messages from the transport
  def handle_info({:mcp_message, {:response, id, result}}, state) do
    state = dispatch_response(state, id, result)
    {:noreply, state}
  end

  def handle_info({:mcp_message, {:notification, method, params}}, state) do
    handle_notification(state, method, params)
    {:noreply, state}
  end

  def handle_info({:mcp_message, {:request, id, method, params}}, state) do
    state = handle_server_request(state, id, method, params)
    {:noreply, state}
  end

  def handle_info({:mcp_closed}, state) do
    Logger.info("[MCP #{state.name}] Transport closed")
    # Reject all pending requests
    state = reject_all_pending(state, :connection_closed)
    notify_owner(state.owner, {:mcp_client_closed, state.name})
    {:noreply, %{state | status: :closed, transport: nil}}
  end

  def handle_info({:mcp_error, reason}, state) do
    Logger.warning("[MCP #{state.name}] Transport error: #{inspect(reason)}")
    {:noreply, state}
  end

  def handle_info({:request_timeout, id}, state) do
    case Map.get(state.pending, id) do
      nil ->
        {:noreply, state}

      {from, _timer_ref} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | pending: Map.delete(state.pending, id)}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:status, _from, state) do
    {:reply, state.status, state}
  end

  def handle_call(:capabilities, _from, state) do
    {:reply, state.capabilities, state}
  end

  def handle_call(:server_info, _from, state) do
    {:reply, state.server_info, state}
  end

  def handle_call(:instructions, _from, state) do
    {:reply, state.instructions, state}
  end

  def handle_call(_call, _from, %{status: status} = state) when status != :connected do
    {:reply, {:error, {:not_connected, status}}, state}
  end

  def handle_call(:list_tools, from, state) do
    if has_capability?(state, "tools") do
      state = send_request(state, from, "tools/list", nil)
      {:noreply, state}
    else
      {:reply, {:ok, []}, state}
    end
  end

  def handle_call({:call_tool, tool_name, args}, from, state) do
    params = %{name: tool_name, arguments: args}
    state = send_request(state, from, "tools/call", params)
    {:noreply, state}
  end

  def handle_call(:list_resources, from, state) do
    if has_capability?(state, "resources") do
      state = send_request(state, from, "resources/list", nil)
      {:noreply, state}
    else
      {:reply, {:ok, []}, state}
    end
  end

  def handle_call({:read_resource, uri}, from, state) do
    params = %{uri: uri}
    state = send_request(state, from, "resources/read", params)
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    if state.transport do
      apply(state.transport_mod, :stop, [state.transport])
    end

    reject_all_pending(state, :shutdown)
    :ok
  end

  # ── Initialize handshake ────────────────────────────────────────────────────

  defp run_initialize(state) do
    id = state.next_id
    params = Protocol.initialize_params(cwd: File.cwd!())
    request = Protocol.build_request(id, "initialize", params)

    case apply(state.transport_mod, :send_message, [state.transport, request]) do
      :ok ->
        wait_for_initialize_response(state, id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Block until we receive the initialize response (matching id)
  defp wait_for_initialize_response(state, expected_id) do
    receive do
      {:mcp_message, {:response, ^expected_id, {:ok, result}}} ->
        capabilities = Map.get(result, "capabilities", %{})

        raw_instructions = Map.get(result, "instructions")
        instructions = truncate_description(raw_instructions)

        server_info_map = Map.get(result, "serverInfo")

        server_info =
          if server_info_map do
            %{
              name: Map.get(server_info_map, "name", ""),
              version: Map.get(server_info_map, "version", "")
            }
          end

        # Send `notifications/initialized` to complete the handshake
        notif = Protocol.build_notification("notifications/initialized")
        apply(state.transport_mod, :send_message, [state.transport, notif])

        {:ok,
         %{
           state
           | next_id: state.next_id + 1,
             capabilities: capabilities,
             server_info: server_info,
             instructions: instructions
         }}

      {:mcp_message, {:response, ^expected_id, {:error, error}}} ->
        code = Map.get(error, :code, 0)

        if code == 401 do
          {:error, :unauthorized}
        else
          {:error, {:rpc_error, error}}
        end

      {:mcp_closed} ->
        {:error, :connection_closed}

      {:mcp_error, reason} ->
        {:error, reason}
    after
      connect_timeout_ms() ->
        {:error, :timeout}
    end
  end

  # ── Request/response plumbing ────────────────────────────────────────────────

  defp send_request(state, from, method, params) do
    id = state.next_id
    request = Protocol.build_request(id, method, params)

    timer_ref =
      Process.send_after(self(), {:request_timeout, id}, @request_timeout_ms)

    pending = Map.put(state.pending, id, {from, timer_ref})

    case apply(state.transport_mod, :send_message, [state.transport, request]) do
      :ok ->
        %{state | next_id: id + 1, pending: pending}

      {:error, reason} ->
        Process.cancel_timer(timer_ref)
        GenServer.reply(from, {:error, reason})
        %{state | next_id: id + 1, pending: Map.delete(pending, id)}
    end
  end

  defp dispatch_response(state, id, result) do
    case Map.get(state.pending, id) do
      nil ->
        Logger.debug("[MCP #{state.name}] Received response for unknown id #{id}")
        state

      {from, timer_ref} ->
        Process.cancel_timer(timer_ref)
        reply = format_response(result)
        GenServer.reply(from, reply)
        %{state | pending: Map.delete(state.pending, id)}
    end
  end

  defp format_response({:ok, result}) do
    # tools/list: unwrap the tools array
    tools = Map.get(result, "tools")
    resources = Map.get(result, "resources")
    contents = Map.get(result, "contents")
    is_error = Map.get(result, "isError", false)

    cond do
      tools != nil -> {:ok, tools}
      resources != nil -> {:ok, resources}
      contents != nil -> {:ok, contents}
      is_error -> {:error, {:tool_error, result}}
      true -> {:ok, result}
    end
  end

  defp format_response({:error, error}) do
    {:error, {:rpc_error, error}}
  end

  defp reject_all_pending(state, reason) do
    Enum.each(state.pending, fn {_id, {from, timer_ref}} ->
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, {:error, reason})
    end)

    %{state | pending: %{}}
  end

  # ── Server-initiated requests ────────────────────────────────────────────────

  # The server may call roots/list to discover workspace roots
  defp handle_server_request(state, id, "roots/list", _params) do
    cwd = File.cwd!()
    result = %{roots: [%{uri: "file://#{cwd}"}]}
    response = Protocol.build_response(id, result)
    apply(state.transport_mod, :send_message, [state.transport, response])
    state
  end

  # Elicitation requests — cancel by default (can be overridden by owner)
  defp handle_server_request(state, id, "elicitation/create", _params) do
    result = %{action: "cancel"}
    response = Protocol.build_response(id, result)
    apply(state.transport_mod, :send_message, [state.transport, response])
    state
  end

  defp handle_server_request(state, id, method, _params) do
    Logger.debug("[MCP #{state.name}] Unhandled server request: #{method}")
    error = Protocol.build_error_response(id, Protocol.method_not_found(), "Method not found")
    apply(state.transport_mod, :send_message, [state.transport, error])
    state
  end

  # ── Notification handling ────────────────────────────────────────────────────

  defp handle_notification(state, "notifications/message", params) do
    level = Map.get(params, "level", "info")
    message = Map.get(params, "data", "")
    Logger.log(log_level(level), "[MCP #{state.name}] #{message}")
  end

  defp handle_notification(state, "notifications/tools/list_changed", _params) do
    notify_owner(state.owner, {:mcp_tools_changed, state.name})
  end

  defp handle_notification(state, "notifications/resources/list_changed", _params) do
    notify_owner(state.owner, {:mcp_resources_changed, state.name})
  end

  defp handle_notification(state, method, _params) do
    Logger.debug("[MCP #{state.name}] Unhandled notification: #{method}")
  end

  # ── Transport startup ────────────────────────────────────────────────────────

  defp start_transport(server_name, config, owner, cwd) do
    type = Map.get(config, :type) || Map.get(config, "type")

    case type do
      t when t in [nil, "stdio"] ->
        start_stdio_transport(server_name, config, owner, cwd)

      "sse" ->
        start_sse_transport(config, owner)

      "http" ->
        start_sse_transport(config, owner)

      other ->
        {:error, {:unsupported_transport, other}}
    end
  end

  defp start_stdio_transport(server_name, config, owner, cwd) do
    command = Map.get(config, :command) || Map.get(config, "command")
    args = Map.get(config, :args) || Map.get(config, "args") || []
    env = Map.get(config, :env) || Map.get(config, "env") || %{}

    unless command do
      raise "stdio transport requires :command"
    end

    opts = [
      command: command,
      args: args,
      env: env,
      owner: owner,
      cwd: cwd
    ]

    case Stdio.start_link(opts) do
      {:ok, pid} ->
        Logger.debug("[MCP #{server_name}] Stdio transport started")
        {:ok, pid, Stdio}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_sse_transport(config, owner) do
    url = Map.get(config, :url) || Map.get(config, "url")
    headers_map = Map.get(config, :headers) || Map.get(config, "headers") || %{}
    access_token = Map.get(config, :access_token) || Map.get(config, "access_token")

    unless url do
      raise "SSE transport requires :url"
    end

    headers_list =
      Enum.map(headers_map, fn {k, v} -> {to_string(k), to_string(v)} end)

    opts = [
      url: url,
      owner: owner,
      headers: headers_list,
      access_token: access_token
    ]

    case SSE.start_link(opts) do
      {:ok, pid} -> {:ok, pid, SSE}
      {:error, reason} -> {:error, reason}
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────────

  defp has_capability?(state, key) do
    case state.capabilities do
      nil -> false
      caps -> Map.has_key?(caps, key)
    end
  end

  defp truncate_description(nil), do: nil

  defp truncate_description(s) when byte_size(s) > @max_description_length do
    String.slice(s, 0, @max_description_length) <> "… [truncated]"
  end

  defp truncate_description(s), do: s

  defp connect_timeout_ms do
    case System.get_env("MCP_TIMEOUT") do
      nil -> @default_connect_timeout_ms
      val -> String.to_integer(val)
    end
  end

  defp notify_owner(owner, message) when is_pid(owner) do
    send(owner, message)
  end

  defp notify_owner(_owner, _message), do: :ok

  defp log_level("debug"), do: :debug
  defp log_level("info"), do: :info
  defp log_level("notice"), do: :notice
  defp log_level("warning"), do: :warning
  defp log_level("error"), do: :error
  defp log_level("critical"), do: :error
  defp log_level("alert"), do: :error
  defp log_level("emergency"), do: :error
  defp log_level(_), do: :info
end
