defmodule ClaudeCode.MCP.Manager do
  @moduledoc """
  MCP server lifecycle manager — a GenServer that owns the registry of all
  MCP server connections.

  Responsibilities:
    - Start MCP clients from loaded config on `start_link/1` or `start_servers/2`.
    - Track status of each server (connected / failed / needs_auth / connecting).
    - React to `{:mcp_client_*}` lifecycle events sent by `ClaudeCode.MCP.Client`.
    - Reconnect failed/closed servers with exponential backoff.
    - Expose `list_all_tools/1` and `call_tool/3` for the Claude query pipeline.
    - Refresh tool/resource listings after `notifications/tools/list_changed` etc.

  ## Lifecycle notifications

  Clients send these messages to their `:owner` (the manager pid):

    - `{:mcp_client_connected, name, client_state}` — server is ready
    - `{:mcp_client_failed, name, reason}` — connection failed
    - `{:mcp_client_needs_auth, name}` — OAuth required
    - `{:mcp_client_closed, name}` — transport closed, reconnect needed
    - `{:mcp_tools_changed, name}` — tool list changed notification
    - `{:mcp_resources_changed, name}` — resource list changed notification

  ## Reconnection

  Closed/failed servers are retried with a 1s, 2s, 4s, 8s, 16s backoff.
  Auth-needed servers are not retried automatically.

  ## Connection batching

  To avoid thundering-herd at startup, servers are connected in batches of
  `MCP_SERVER_CONNECTION_BATCH_SIZE` (default 3), matching the TS source.
  """

  use GenServer

  require Logger

  alias ClaudeCode.MCP.Client
  alias ClaudeCode.MCP.Config

  @default_batch_size 3
  # Backoff steps in milliseconds: 1s, 2s, 4s, 8s, 16s
  @backoff_ms [1_000, 2_000, 4_000, 8_000, 16_000]

  defstruct [
    :cwd,
    :user_config_dir,
    # %{name => %{pid, status, config, tools, resources, reconnect_attempt}}
    servers: %{},
    # Config that was loaded at startup (kept for reconnection)
    config: %{}
  ]

  @type server_entry :: %{
          pid: pid() | nil,
          status: Client.status() | :reconnecting,
          config: Config.scoped_config(),
          tools: [map()],
          resources: [map()],
          reconnect_attempt: non_neg_integer()
        }

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Start the manager.

  Options:
    - `:cwd`             — working directory (used for stdio servers and .mcp.json)
    - `:user_config_dir` — override ~/.claude path
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Start MCP servers from the given `servers_config` map.
  Each entry is `name => config_map`.
  Any previously running servers with the same name are kept unless the
  config has changed; changed-config servers are restarted.
  """
  @spec start_servers(GenServer.server(), %{String.t() => map()}) :: :ok
  def start_servers(manager \\ __MODULE__, servers_config) do
    GenServer.cast(manager, {:start_servers, servers_config})
  end

  @doc "Stop a specific MCP server by name."
  @spec stop_server(GenServer.server(), String.t()) :: :ok
  def stop_server(manager \\ __MODULE__, name) do
    GenServer.call(manager, {:stop_server, name})
  end

  @doc "Return the current status of a server: :connected, :failed, etc."
  @spec server_status(GenServer.server(), String.t()) :: Client.status() | :unknown
  def server_status(manager \\ __MODULE__, name) do
    GenServer.call(manager, {:server_status, name})
  end

  @doc "Return aggregated tool list from all connected servers, normalised."
  @spec list_all_tools(GenServer.server()) :: [map()]
  def list_all_tools(manager \\ __MODULE__) do
    GenServer.call(manager, :list_all_tools, 10_000)
  end

  @doc "Return all resources from all connected servers."
  @spec list_all_resources(GenServer.server()) :: [map()]
  def list_all_resources(manager \\ __MODULE__) do
    GenServer.call(manager, :list_all_resources, 10_000)
  end

  @doc """
  Call a tool on the appropriate MCP server.

  `tool_name` may be either:
    - A fully-qualified `mcp__servername__toolname` string
    - Just the tool name if `server_name` is given explicitly
  """
  @spec call_tool(GenServer.server(), String.t(), map()) ::
          {:ok, term()} | {:error, term()}
  def call_tool(manager \\ __MODULE__, qualified_tool_name, args) do
    GenServer.call(manager, {:call_tool, qualified_tool_name, args}, :infinity)
  end

  @doc "Return a summary of all servers and their statuses."
  @spec summary(GenServer.server()) :: [%{name: String.t(), status: term()}]
  def summary(manager \\ __MODULE__) do
    GenServer.call(manager, :summary)
  end

  @doc "Reload configs from disk and reconcile running servers."
  @spec reload(GenServer.server(), keyword()) :: :ok
  def reload(manager \\ __MODULE__, opts \\ []) do
    GenServer.cast(manager, {:reload, opts})
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    user_config_dir = Keyword.get(opts, :user_config_dir)

    state = %__MODULE__{
      cwd: cwd,
      user_config_dir: user_config_dir
    }

    # Load config and start servers asynchronously so init/1 returns quickly
    {:ok, state, {:continue, :load_and_start}}
  end

  @impl GenServer
  def handle_continue(:load_and_start, state) do
    config_opts = build_config_opts(state)
    {servers_config, errors} = Config.load_all(config_opts)

    Enum.each(errors, fn {scope, msg} ->
      Logger.warning("[MCP Manager] Config error (#{scope}): #{msg}")
    end)

    {:noreply, do_start_servers(state, servers_config)}
  end

  @impl GenServer
  def handle_cast({:start_servers, servers_config}, state) do
    {:noreply, do_start_servers(state, servers_config)}
  end

  def handle_cast({:reload, opts}, state) do
    config_opts = build_config_opts(state) |> Keyword.merge(opts)
    {servers_config, _errors} = Config.load_all(config_opts)
    {:noreply, do_start_servers(state, servers_config)}
  end

  @impl GenServer
  def handle_call({:stop_server, name}, _from, state) do
    state = do_stop_server(state, name)
    {:reply, :ok, state}
  end

  def handle_call({:server_status, name}, _from, state) do
    status =
      case Map.get(state.servers, name) do
        nil -> :unknown
        entry -> entry.status
      end

    {:reply, status, state}
  end

  def handle_call(:list_all_tools, _from, state) do
    tools =
      state.servers
      |> Enum.flat_map(fn {_name, entry} ->
        if entry.status == :connected, do: entry.tools, else: []
      end)

    {:reply, tools, state}
  end

  def handle_call(:list_all_resources, _from, state) do
    resources =
      state.servers
      |> Enum.flat_map(fn {_name, entry} ->
        if entry.status == :connected, do: entry.resources, else: []
      end)

    {:reply, resources, state}
  end

  def handle_call({:call_tool, qualified_name, args}, from, state) do
    case Config.parse_tool_name(qualified_name) do
      {:ok, {server_name, tool_name}} ->
        case Map.get(state.servers, server_name) do
          nil ->
            {:reply, {:error, {:server_not_found, server_name}}, state}

          %{status: :connected, pid: pid} ->
            # Delegate to the client — reply from there
            Task.start(fn ->
              result = Client.call_tool(pid, tool_name, args)
              GenServer.reply(from, result)
            end)

            {:noreply, state}

          %{status: status} ->
            {:reply, {:error, {:server_not_connected, server_name, status}}, state}
        end

      :error ->
        {:reply, {:error, {:invalid_tool_name, qualified_name}}, state}
    end
  end

  def handle_call(:summary, _from, state) do
    summary =
      Enum.map(state.servers, fn {name, entry} ->
        %{name: name, status: entry.status, tools: length(entry.tools)}
      end)

    {:reply, summary, state}
  end

  # ── Client lifecycle events ─────────────────────────────────────────────────

  @impl GenServer
  def handle_info({:mcp_client_connected, name, client_state}, state) do
    Logger.info("[MCP Manager] #{name} connected")

    # Fetch tools and resources from the newly connected client
    pid = client_state_pid(client_state, state, name)

    state =
      update_server(state, name, fn entry ->
        %{entry | status: :connected, pid: pid, reconnect_attempt: 0}
      end)

    # Fetch tools asynchronously
    Task.start(fn ->
      fetch_and_cache(name, pid)
    end)

    {:noreply, state}
  end

  def handle_info({:mcp_client_failed, name, reason}, state) do
    Logger.error("[MCP Manager] #{name} failed: #{inspect(reason)}")
    state = update_server(state, name, fn e -> %{e | status: :failed, pid: nil} end)
    state = schedule_reconnect(state, name)
    {:noreply, state}
  end

  def handle_info({:mcp_client_needs_auth, name}, state) do
    Logger.warning("[MCP Manager] #{name} needs authentication")
    state = update_server(state, name, fn e -> %{e | status: :needs_auth, pid: nil} end)
    # No automatic reconnect for auth-needed servers
    {:noreply, state}
  end

  def handle_info({:mcp_client_closed, name}, state) do
    Logger.info("[MCP Manager] #{name} closed — scheduling reconnect")
    state = update_server(state, name, fn e -> %{e | status: :closed, pid: nil} end)
    state = schedule_reconnect(state, name)
    {:noreply, state}
  end

  def handle_info({:mcp_tools_changed, name}, state) do
    Logger.debug("[MCP Manager] #{name} tools changed — refreshing")

    case get_in(state.servers, [name, :pid]) do
      nil ->
        {:noreply, state}

      pid ->
        manager = self()

        Task.start(fn ->
          case Client.list_tools(pid) do
            {:ok, tools} ->
              normalized = normalize_tools(name, tools)
              send(manager, {:tools_fetched, name, normalized})

            _ ->
              :ok
          end
        end)

        {:noreply, state}
    end
  end

  def handle_info({:mcp_resources_changed, name}, state) do
    case get_in(state.servers, [name, :pid]) do
      nil ->
        {:noreply, state}

      pid ->
        manager = self()

        Task.start(fn ->
          case Client.list_resources(pid) do
            {:ok, resources} ->
              tagged = Enum.map(resources, &Map.put(&1, :server, name))
              send(manager, {:resources_fetched, name, tagged})

            _ ->
              :ok
          end
        end)

        {:noreply, state}
    end
  end

  def handle_info({:tools_fetched, name, tools}, state) do
    state = update_server(state, name, fn e -> %{e | tools: tools} end)
    {:noreply, state}
  end

  def handle_info({:resources_fetched, name, resources}, state) do
    state = update_server(state, name, fn e -> %{e | resources: resources} end)
    {:noreply, state}
  end

  def handle_info({:reconnect, name}, state) do
    Logger.info("[MCP Manager] Reconnecting #{name}")

    case Map.get(state.servers, name) do
      nil ->
        {:noreply, state}

      entry ->
        state = do_connect_server(state, name, entry.config)
        {:noreply, state}
    end
  end

  # Task result from fetch_and_cache
  def handle_info({ref, {:tools_and_resources, name, tools, resources}}, state)
      when is_reference(ref) do
    state =
      update_server(state, name, fn e ->
        %{e | tools: tools, resources: resources}
      end)

    {:noreply, state}
  end

  def handle_info({ref, _result}, state) when is_reference(ref), do: {:noreply, state}
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private helpers ─────────────────────────────────────────────────────────

  defp do_start_servers(state, servers_config) do
    batch_size = connection_batch_size()

    # Filter out disabled servers
    active_configs =
      servers_config
      |> Enum.reject(fn {name, _config} ->
        Config.disabled?(name, cwd: state.cwd)
      end)

    # Stop servers that are no longer in config
    removed = Map.keys(state.servers) -- Enum.map(active_configs, &elem(&1, 0))

    state =
      Enum.reduce(removed, state, fn name, acc ->
        do_stop_server(acc, name)
      end)

    # Connect new/changed servers in batches
    active_configs
    |> Enum.chunk_every(batch_size)
    |> Enum.reduce(state, fn batch, acc ->
      Enum.reduce(batch, acc, fn {name, config}, acc2 ->
        existing = Map.get(acc2.servers, name)

        if should_connect?(existing, config) do
          do_connect_server(acc2, name, config)
        else
          acc2
        end
      end)
    end)
  end

  defp should_connect?(nil, _config), do: true

  defp should_connect?(%{status: :connected, config: existing_config}, new_config) do
    # Reconnect if config changed (strip scope for comparison)
    strip_scope(existing_config) != strip_scope(new_config)
  end

  defp should_connect?(%{status: s}, _config) when s in [:connecting, :reconnecting], do: false
  defp should_connect?(_entry, _config), do: true

  defp do_connect_server(state, name, config) do
    manager = self()
    cwd = state.cwd

    opts = [
      name: name,
      config: config,
      owner: manager,
      cwd: cwd
    ]

    case Client.start_link(opts) do
      {:ok, pid} ->
        entry = %{
          pid: pid,
          status: :connecting,
          config: config,
          tools: [],
          resources: [],
          reconnect_attempt: current_reconnect_attempt(state, name)
        }

        %{state | servers: Map.put(state.servers, name, entry)}

      {:error, reason} ->
        Logger.error("[MCP Manager] Failed to start client for #{name}: #{inspect(reason)}")
        entry = %{
          pid: nil,
          status: :failed,
          config: config,
          tools: [],
          resources: [],
          reconnect_attempt: 0
        }

        %{state | servers: Map.put(state.servers, name, entry)}
    end
  end

  defp do_stop_server(state, name) do
    case Map.get(state.servers, name) do
      nil ->
        state

      %{pid: nil} ->
        %{state | servers: Map.delete(state.servers, name)}

      %{pid: pid} ->
        Process.unlink(pid)
        catch_and_ignore(fn -> Client.stop(pid) end)
        %{state | servers: Map.delete(state.servers, name)}
    end
  end

  defp schedule_reconnect(state, name) do
    entry = Map.get(state.servers, name)
    attempt = (entry && entry.reconnect_attempt) || 0
    max_attempt = length(@backoff_ms) - 1
    backoff = Enum.at(@backoff_ms, min(attempt, max_attempt))

    Process.send_after(self(), {:reconnect, name}, backoff)

    update_server(state, name, fn e ->
      %{e | status: :reconnecting, reconnect_attempt: attempt + 1}
    end)
  end

  defp fetch_and_cache(name, pid) do
    tools =
      case Client.list_tools(pid) do
        {:ok, raw_tools} -> normalize_tools(name, raw_tools)
        _ -> []
      end

    resources =
      case Client.list_resources(pid) do
        {:ok, raw} -> Enum.map(raw, &Map.put(&1, :server, name))
        _ -> []
      end

    {:tools_and_resources, name, tools, resources}
  end

  defp normalize_tools(server_name, raw_tools) when is_list(raw_tools) do
    Enum.map(raw_tools, fn tool ->
      raw_name = tool["name"] || tool[:name] || ""
      qualified = Config.build_tool_name(server_name, raw_name)
      desc = truncate_description(tool["description"] || tool[:description])

      %{
        name: qualified,
        original_name: raw_name,
        server_name: server_name,
        description: desc,
        input_schema: tool["inputSchema"] || tool[:inputSchema] || %{},
        annotations: tool["annotations"] || tool[:annotations]
      }
    end)
  end

  defp normalize_tools(_server_name, _), do: []

  defp truncate_description(nil), do: ""
  # 2048 chars matches MAX_MCP_DESCRIPTION_LENGTH in TS
  defp truncate_description(s) when byte_size(s) > 2048,
    do: String.slice(s, 0, 2048) <> "… [truncated]"

  defp truncate_description(s), do: s

  defp update_server(state, name, fun) do
    case Map.get(state.servers, name) do
      nil -> state
      entry -> %{state | servers: Map.put(state.servers, name, fun.(entry))}
    end
  end

  defp current_reconnect_attempt(state, name) do
    case Map.get(state.servers, name) do
      nil -> 0
      entry -> entry.reconnect_attempt
    end
  end

  defp build_config_opts(state) do
    opts = [cwd: state.cwd]
    if state.user_config_dir, do: [{:user_config_dir, state.user_config_dir} | opts], else: opts
  end

  defp connection_batch_size do
    case System.get_env("MCP_SERVER_CONNECTION_BATCH_SIZE") do
      nil -> @default_batch_size
      val -> String.to_integer(val)
    end
  end

  defp strip_scope(config), do: Map.delete(config, :scope)

  # When the manager receives {:mcp_client_connected, name, client_state}, the
  # client_state is the GenServer state struct.  We need the pid from the
  # servers registry since the struct carries no pid field.
  defp client_state_pid(_client_state, state, name) do
    case Map.get(state.servers, name) do
      %{pid: pid} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  defp catch_and_ignore(fun) do
    try do
      fun.()
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end
end
