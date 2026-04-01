defmodule ClaudeCode.Services.LSP.Manager do
  @moduledoc """
  LSP (Language Server Protocol) server manager.

  Manages a pool of LSP server instances keyed by server name and routes
  requests to the correct server based on the file extension.

  ## Lifecycle

  1. Call `start_link/1` to start the manager as a supervised GenServer.
  2. Call `initialize/1` to load configured servers and build the extension map.
  3. Use `open_file/3`, `change_file/3`, `save_file/2`, `close_file/2` to
     synchronise document lifecycle with servers.
  4. Use `send_request/4` to issue JSON-RPC requests (server auto-starts).
  5. Call `shutdown/1` to stop all servers and clear state.

  ## Configuration

  Servers are loaded from the application environment under
  `:claude_code, :lsp_servers`. Each entry is:

      %{
        name: "tsserver",
        command: "typescript-language-server --stdio",
        extension_to_language: %{".ts" => "typescript", ".tsx" => "typescriptreact"}
      }

  ## File tracking

  The manager tracks which files have been sent `didOpen` to which server.
  `change_file/3` auto-promotes to `didOpen` if the file was not opened yet
  (LSP protocol requires `didOpen` before any `didChange`).

  Ported from: src/services/lsp/LSPServerManager.ts, LSPServerInstance.ts,
               LSPClient.ts, LSPDiagnosticRegistry.ts, config.ts (7 files)
  """

  use GenServer

  require Logger

  alias ClaudeCode.Services.LSP.DiagnosticRegistry
  alias ClaudeCode.Services.LSP.ServerInstance

  # ── Types ───────────────────────────────────────────────────────────────

  @type server_config :: %{
          required(:name) => String.t(),
          required(:command) => String.t(),
          required(:extension_to_language) => %{String.t() => String.t()},
          optional(:root_uri) => String.t() | nil,
          optional(:initialization_options) => map()
        }

  @type server_state :: :stopped | :starting | :running | :error

  @type t :: GenServer.server()

  # ── Client API ──────────────────────────────────────────────────────────

  @doc """
  Start the LSP manager as a named or anonymous GenServer.

  Pass `:name` in opts to register it (e.g. `name: __MODULE__`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name_opt, rest} = Keyword.pop(opts, :name)
    gen_opts = if name_opt, do: [name: name_opt], else: []
    GenServer.start_link(__MODULE__, rest, gen_opts)
  end

  @doc """
  Load server configurations and build the extension→server map.

  Must be called before any file operations.
  """
  @spec initialize(t()) :: :ok | {:error, term()}
  def initialize(manager \\ __MODULE__) do
    GenServer.call(manager, :initialize, 30_000)
  end

  @doc """
  Shut down all running servers and clear all state.
  """
  @spec shutdown(t()) :: :ok | {:error, term()}
  def shutdown(manager \\ __MODULE__) do
    GenServer.call(manager, :shutdown, 30_000)
  end

  @doc """
  Return the `ServerInstance` pid for the given file path, or `nil` if none applies.
  """
  @spec get_server_for_file(t(), String.t()) :: {:ok, pid()} | {:error, :no_server}
  def get_server_for_file(manager \\ __MODULE__, file_path) do
    GenServer.call(manager, {:get_server_for_file, file_path})
  end

  @doc """
  Ensure the LSP server for the file is started, auto-starting it if needed.
  Returns `{:ok, pid}` or `{:error, :no_server}`.
  """
  @spec ensure_server_started(t(), String.t()) :: {:ok, pid()} | {:error, :no_server | term()}
  def ensure_server_started(manager \\ __MODULE__, file_path) do
    GenServer.call(manager, {:ensure_server_started, file_path}, 30_000)
  end

  @doc """
  Send a JSON-RPC request to the appropriate server for the file.

  Returns `{:ok, result}` or `{:error, reason}`.
  """
  @spec send_request(t(), String.t(), String.t(), term()) ::
          {:ok, term()} | {:error, :no_server | term()}
  def send_request(manager \\ __MODULE__, file_path, method, params) do
    GenServer.call(manager, {:send_request, file_path, method, params}, 30_000)
  end

  @doc """
  Notify the LSP server that `file_path` has been opened with `content`.
  """
  @spec open_file(t(), String.t(), String.t()) :: :ok | {:error, term()}
  def open_file(manager \\ __MODULE__, file_path, content) do
    GenServer.call(manager, {:open_file, file_path, content}, 10_000)
  end

  @doc """
  Notify the LSP server that `file_path` has changed to `content`.
  Auto-opens the file if it was not previously opened.
  """
  @spec change_file(t(), String.t(), String.t()) :: :ok | {:error, term()}
  def change_file(manager \\ __MODULE__, file_path, content) do
    GenServer.call(manager, {:change_file, file_path, content}, 10_000)
  end

  @doc """
  Notify the LSP server that `file_path` has been saved (triggers diagnostics).
  """
  @spec save_file(t(), String.t()) :: :ok | {:error, term()}
  def save_file(manager \\ __MODULE__, file_path) do
    GenServer.call(manager, {:save_file, file_path}, 10_000)
  end

  @doc """
  Notify the LSP server that `file_path` has been closed.
  """
  @spec close_file(t(), String.t()) :: :ok | {:error, term()}
  def close_file(manager \\ __MODULE__, file_path) do
    GenServer.call(manager, {:close_file, file_path}, 10_000)
  end

  @doc """
  Return `true` if `file_path` has already been sent `didOpen` to a server.
  """
  @spec file_open?(t(), String.t()) :: boolean()
  def file_open?(manager \\ __MODULE__, file_path) do
    GenServer.call(manager, {:file_open?, file_path})
  end

  @doc """
  Return a map of `server_name => server_pid` for all registered servers.
  """
  @spec all_servers(t()) :: %{String.t() => pid()}
  def all_servers(manager \\ __MODULE__) do
    GenServer.call(manager, :all_servers)
  end

  # ── GenServer callbacks ──────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    state = %{
      # server_name => pid (ServerInstance)
      servers: %{},
      # extension (e.g. ".ts") => [server_name]
      extension_map: %{},
      # file_uri => server_name
      opened_files: %{},
      initialized: false
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:initialize, _from, state) do
    configs = load_server_configs()
    {servers, ext_map, errors} = start_configured_servers(configs)

    if errors != [] do
      Logger.warning("[LSP.Manager] Initialization errors: #{inspect(errors)}")
    end

    Logger.debug("[LSP.Manager] Initialized with #{map_size(servers)} server(s)")

    new_state = %{state | servers: servers, extension_map: ext_map, initialized: true}
    {:reply, :ok, new_state}
  end

  def handle_call(:shutdown, _from, state) do
    results =
      state.servers
      |> Enum.filter(fn {_name, pid} -> Process.alive?(pid) end)
      |> Enum.map(fn {name, pid} ->
        case ServerInstance.stop(pid) do
          :ok -> {:ok, name}
          {:error, r} -> {:error, name, r}
        end
      end)

    errors =
      Enum.flat_map(results, fn
        {:ok, _} -> []
        {:error, n, r} -> ["#{n}: #{inspect(r)}"]
      end)

    new_state = %{state | servers: %{}, extension_map: %{}, opened_files: %{}}

    if errors != [] do
      {:reply, {:error, "Failed to stop: #{Enum.join(errors, "; ")}"}, new_state}
    else
      {:reply, :ok, new_state}
    end
  end

  def handle_call({:get_server_for_file, file_path}, _from, state) do
    case find_server_pid(file_path, state) do
      nil -> {:reply, {:error, :no_server}, state}
      pid -> {:reply, {:ok, pid}, state}
    end
  end

  def handle_call({:ensure_server_started, file_path}, _from, state) do
    case find_server_pid(file_path, state) do
      nil ->
        {:reply, {:error, :no_server}, state}

      pid ->
        status = ServerInstance.state(pid)

        if status in [:stopped, :error] do
          case ServerInstance.start(pid) do
            :ok -> {:reply, {:ok, pid}, state}
            {:error, r} -> {:reply, {:error, r}, state}
          end
        else
          {:reply, {:ok, pid}, state}
        end
    end
  end

  def handle_call({:send_request, file_path, method, params}, _from, state) do
    case ensure_server_pid_started(file_path, state) do
      {:ok, pid} ->
        result = ServerInstance.send_request(pid, method, params)
        {:reply, result, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:open_file, file_path, content}, _from, state) do
    file_uri = file_uri(file_path)

    case ensure_server_pid_started(file_path, state) do
      {:ok, pid} ->
        if Map.get(state.opened_files, file_uri) == ServerInstance.name(pid) do
          {:reply, :ok, state}
        else
          lang_id = language_id_for(file_path, pid)

          case ServerInstance.send_notification(pid, "textDocument/didOpen", %{
                 textDocument: %{
                   uri: file_uri,
                   languageId: lang_id,
                   version: 1,
                   text: content
                 }
               }) do
            :ok ->
              new_state = put_in(state.opened_files[file_uri], ServerInstance.name(pid))
              {:reply, :ok, new_state}

            {:error, _} = err ->
              {:reply, err, state}
          end
        end

      {:error, :no_server} ->
        {:reply, :ok, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:change_file, file_path, content}, _from, state) do
    file_uri = file_uri(file_path)

    case find_server_pid(file_path, state) do
      nil ->
        {:reply, :ok, state}

      pid ->
        server_name = ServerInstance.name(pid)

        if ServerInstance.state(pid) == :running and
             Map.get(state.opened_files, file_uri) == server_name do
          case ServerInstance.send_notification(pid, "textDocument/didChange", %{
                 textDocument: %{uri: file_uri, version: 1},
                 contentChanges: [%{text: content}]
               }) do
            :ok -> {:reply, :ok, state}
            err -> {:reply, err, state}
          end
        else
          # Not opened yet — delegate to open_file logic
          {reply, new_state} = do_open_file(file_path, content, state)
          {:reply, reply, new_state}
        end
    end
  end

  def handle_call({:save_file, file_path}, _from, state) do
    file_uri = file_uri(file_path)

    case find_server_pid(file_path, state) do
      nil ->
        {:reply, :ok, state}

      pid ->
        if ServerInstance.state(pid) == :running do
          result =
            ServerInstance.send_notification(pid, "textDocument/didSave", %{
              textDocument: %{uri: file_uri}
            })

          {:reply, result, state}
        else
          {:reply, :ok, state}
        end
    end
  end

  def handle_call({:close_file, file_path}, _from, state) do
    file_uri = file_uri(file_path)

    case find_server_pid(file_path, state) do
      nil ->
        {:reply, :ok, state}

      pid ->
        if ServerInstance.state(pid) == :running do
          case ServerInstance.send_notification(pid, "textDocument/didClose", %{
                 textDocument: %{uri: file_uri}
               }) do
            :ok ->
              new_state = %{state | opened_files: Map.delete(state.opened_files, file_uri)}
              {:reply, :ok, new_state}

            err ->
              {:reply, err, state}
          end
        else
          {:reply, :ok, state}
        end
    end
  end

  def handle_call({:file_open?, file_path}, _from, state) do
    file_uri = file_uri(file_path)
    {:reply, Map.has_key?(state.opened_files, file_uri), state}
  end

  def handle_call(:all_servers, _from, state) do
    {:reply, state.servers, state}
  end

  # ── Private ───────────────────────────────────────────────────────────

  defp load_server_configs do
    Application.get_env(:claude_code, :lsp_servers, [])
  end

  defp start_configured_servers(configs) do
    Enum.reduce(configs, {%{}, %{}, []}, fn cfg, {servers, ext_map, errors} ->
      case validate_server_config(cfg) do
        :ok ->
          case ServerInstance.start_link(cfg) do
            {:ok, pid} ->
              new_servers = Map.put(servers, cfg.name, pid)
              new_ext_map = register_extensions(ext_map, cfg)
              {new_servers, new_ext_map, errors}

            {:error, r} ->
              {servers, ext_map, errors ++ ["#{cfg.name}: #{inspect(r)}"]}
          end

        {:error, msg} ->
          {servers, ext_map, errors ++ [msg]}
      end
    end)
  end

  defp validate_server_config(cfg) do
    cond do
      not Map.has_key?(cfg, :command) or not is_binary(cfg.command) ->
        {:error, "#{cfg[:name]}: missing :command"}

      not Map.has_key?(cfg, :extension_to_language) or
          map_size(cfg.extension_to_language) == 0 ->
        {:error, "#{cfg[:name]}: missing :extension_to_language"}

      true ->
        :ok
    end
  end

  defp register_extensions(ext_map, cfg) do
    Enum.reduce(cfg.extension_to_language, ext_map, fn {ext, _lang}, acc ->
      normalized = String.downcase(ext)
      existing = Map.get(acc, normalized, [])
      Map.put(acc, normalized, existing ++ [cfg.name])
    end)
  end

  defp find_server_pid(file_path, state) do
    ext = file_extension(file_path)
    server_names = Map.get(state.extension_map, ext, [])

    case server_names do
      [name | _] -> Map.get(state.servers, name)
      [] -> nil
    end
  end

  defp ensure_server_pid_started(file_path, state) do
    case find_server_pid(file_path, state) do
      nil ->
        {:error, :no_server}

      pid ->
        status = ServerInstance.state(pid)

        if status in [:stopped, :error] do
          case ServerInstance.start(pid) do
            :ok -> {:ok, pid}
            {:error, r} -> {:error, r}
          end
        else
          {:ok, pid}
        end
    end
  end

  defp do_open_file(file_path, content, state) do
    file_uri = file_uri(file_path)

    case ensure_server_pid_started(file_path, state) do
      {:ok, pid} ->
        lang_id = language_id_for(file_path, pid)

        case ServerInstance.send_notification(pid, "textDocument/didOpen", %{
               textDocument: %{uri: file_uri, languageId: lang_id, version: 1, text: content}
             }) do
          :ok ->
            {:ok, put_in(state.opened_files[file_uri], ServerInstance.name(pid))}

          {:error, _} = err ->
            {err, state}
        end

      {:error, :no_server} ->
        {:ok, state}

      {:error, _} = err ->
        {err, state}
    end
  end

  defp language_id_for(file_path, pid) do
    ext = file_extension(file_path)
    config = ServerInstance.config(pid)
    Map.get(config.extension_to_language, ext, "plaintext")
  end

  defp file_extension(path) do
    path |> Path.extname() |> String.downcase()
  end

  defp file_uri(path) do
    abs = Path.expand(path)
    "file://#{abs}"
  end
end

defmodule ClaudeCode.Services.LSP.DiagnosticRegistry do
  @moduledoc """
  Registry for LSP diagnostic messages (errors/warnings) per document URI.

  Stores the latest diagnostics published via `textDocument/publishDiagnostics`
  and provides lookup by file path.

  Ported from: src/services/lsp/LSPDiagnosticRegistry.ts
  """

  use Agent

  @type diagnostic :: %{
          required(:range) => map(),
          required(:severity) => 1..4,
          required(:message) => String.t(),
          optional(:code) => String.t() | number(),
          optional(:source) => String.t()
        }

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{} end, name: __MODULE__)
  end

  @doc "Store diagnostics for a document URI."
  @spec put(String.t(), [diagnostic()]) :: :ok
  def put(uri, diagnostics) do
    Agent.update(__MODULE__, &Map.put(&1, uri, diagnostics))
  end

  @doc "Retrieve diagnostics for a document URI."
  @spec get(String.t()) :: [diagnostic()]
  def get(uri) do
    Agent.get(__MODULE__, &Map.get(&1, uri, []))
  end

  @doc "Clear diagnostics for a document URI."
  @spec clear(String.t()) :: :ok
  def clear(uri) do
    Agent.update(__MODULE__, &Map.delete(&1, uri))
  end

  @doc "Return all URIs with active diagnostics."
  @spec all_uris() :: [String.t()]
  def all_uris do
    Agent.get(__MODULE__, &Map.keys/1)
  end
end

defmodule ClaudeCode.Services.LSP.ServerInstance do
  @moduledoc """
  Thin wrapper around a single LSP server subprocess.

  Manages:
  - Starting and stopping the language server process
  - Sending JSON-RPC requests (synchronous, with timeout)
  - Sending JSON-RPC notifications (fire-and-forget)
  - Registering server-initiated request handlers (e.g. workspace/configuration)

  State machine: `:stopped → :starting → :running ↔ :error`

  Ported from: src/services/lsp/LSPServerInstance.ts, LSPClient.ts
  """

  use GenServer

  require Logger

  @type state :: :stopped | :starting | :running | :error

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(config) do
    GenServer.start_link(__MODULE__, config)
  end

  @spec start(pid()) :: :ok | {:error, term()}
  def start(pid), do: GenServer.call(pid, :start, 15_000)

  @spec stop(pid()) :: :ok | {:error, term()}
  def stop(pid), do: GenServer.call(pid, :stop, 10_000)

  @spec state(pid()) :: state()
  def state(pid), do: GenServer.call(pid, :get_state)

  @spec name(pid()) :: String.t()
  def name(pid), do: GenServer.call(pid, :get_name)

  @spec config(pid()) :: map()
  def config(pid), do: GenServer.call(pid, :get_config)

  @spec send_request(pid(), String.t(), term()) :: {:ok, term()} | {:error, term()}
  def send_request(pid, method, params) do
    GenServer.call(pid, {:send_request, method, params}, 30_000)
  end

  @spec send_notification(pid(), String.t(), term()) :: :ok | {:error, term()}
  def send_notification(pid, method, params) do
    GenServer.call(pid, {:send_notification, method, params}, 10_000)
  end

  @spec on_request(pid(), String.t(), function()) :: :ok
  def on_request(pid, method, handler) do
    GenServer.cast(pid, {:register_handler, method, handler})
  end

  @impl true
  def init(config) do
    {:ok,
     %{
       config: config,
       server_state: :stopped,
       port: nil,
       pending_requests: %{},
       next_id: 1,
       request_handlers: %{},
       # Accumulation buffer for partial LSP frames received from the port.
       recv_buffer: ""
     }}
  end

  @impl true
  def handle_call(:start, _from, %{server_state: :running} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:start, _from, state) do
    case start_server_process(state.config) do
      {:ok, port} ->
        new_state = %{state | server_state: :starting, port: port}
        {:reply, :ok, new_state}

      {:error, _} = err ->
        {:reply, err, %{state | server_state: :error}}
    end
  end

  def handle_call(:stop, _from, %{port: nil} = state) do
    {:reply, :ok, %{state | server_state: :stopped}}
  end

  def handle_call(:stop, _from, state) do
    if is_port(state.port), do: Port.close(state.port)
    {:reply, :ok, %{state | server_state: :stopped, port: nil, pending_requests: %{}}}
  end

  def handle_call(:get_state, _from, state), do: {:reply, state.server_state, state}
  def handle_call(:get_name, _from, state), do: {:reply, state.config.name, state}
  def handle_call(:get_config, _from, state), do: {:reply, state.config, state}

  def handle_call({:send_request, _method, _params}, _from, %{server_state: :stopped} = state) do
    {:reply, {:error, :server_not_running}, state}
  end

  def handle_call({:send_request, method, params}, from, state) do
    id = state.next_id
    msg = Jason.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params})

    case send_to_port(state.port, msg) do
      :ok ->
        new_pending = Map.put(state.pending_requests, id, from)
        {:noreply, %{state | next_id: id + 1, pending_requests: new_pending}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:send_notification, _method, _params}, _from, %{server_state: :stopped} = s) do
    {:reply, {:error, :server_not_running}, s}
  end

  def handle_call({:send_notification, method, params}, _from, state) do
    msg = Jason.encode!(%{jsonrpc: "2.0", method: method, params: params})
    result = send_to_port(state.port, msg)
    {:reply, result, state}
  end

  @impl true
  def handle_cast({:register_handler, method, handler}, state) do
    {:noreply, put_in(state.request_handlers[method], handler)}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    # Append newly arrived bytes to the receive buffer, then drain complete
    # LSP messages.  The LSP base protocol wraps every JSON-RPC message in a
    # Content-Length header:  "Content-Length: N\r\n\r\n<N bytes of JSON>".
    # Port chunks do not respect message boundaries, so we must buffer.
    new_state = process_incoming_data(state.recv_buffer <> data, state)
    {:noreply, new_state}
  end

  def handle_info({port, :closed}, %{port: port} = state) do
    Logger.warning("[LSP.ServerInstance] #{state.config.name}: port closed unexpectedly")
    {:noreply, %{state | server_state: :error, port: nil}}
  end

  def handle_info({:EXIT, port, reason}, %{port: port} = state) do
    Logger.warning("[LSP.ServerInstance] #{state.config.name}: port exited: #{inspect(reason)}")
    {:noreply, %{state | server_state: :error, port: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private ─────────────────────────────────────────────────────────────

  defp start_server_process(config) do
    args = String.split(config.command)
    [cmd | argv] = args

    try do
      port =
        Port.open(
          {:spawn_executable, System.find_executable(cmd)},
          [:binary, :use_stdio, {:args, argv}]
        )

      {:ok, port}
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  defp send_to_port(nil, _msg), do: {:error, :no_port}

  defp send_to_port(port, msg) do
    header = "Content-Length: #{byte_size(msg)}\r\n\r\n"

    try do
      Port.command(port, header <> msg)
      :ok
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  # Parse and dispatch as many complete LSP frames as are available in `buf`.
  # Any trailing incomplete frame is stored back in `state.recv_buffer`.
  #
  # The LSP base-protocol wire format is:
  #   Content-Length: <N>\r\n
  #   \r\n
  #   <N bytes of UTF-8 JSON>
  #
  # Multiple messages may arrive in a single port chunk, and a single message
  # may be split across multiple chunks — both cases are handled by this loop.
  defp process_incoming_data(buf, state) do
    case parse_lsp_frame(buf) do
      {:ok, json_body, rest} ->
        new_state = dispatch_lsp_message(json_body, state)
        # Recurse: there may be additional complete frames in `rest`.
        process_incoming_data(rest, new_state)

      :incomplete ->
        # Not enough data yet — save the buffer and wait for more port data.
        %{state | recv_buffer: buf}

      :error ->
        Logger.warning("[LSP.ServerInstance] #{state.config.name}: malformed frame, dropping buffer")
        %{state | recv_buffer: ""}
    end
  end

  # Attempt to extract one complete LSP frame from `buf`.
  # Returns {:ok, json_body, remaining_buf}, :incomplete, or :error.
  defp parse_lsp_frame(buf) do
    case :binary.split(buf, "\r\n\r\n") do
      [_header] ->
        # Header separator not yet received.
        :incomplete

      [header, rest] ->
        case Regex.run(~r/Content-Length:\s*(\d+)/i, header, capture: :all_but_first) do
          [length_str] ->
            content_length = String.to_integer(length_str)

            if byte_size(rest) >= content_length do
              json_body = binary_part(rest, 0, content_length)
              remaining = binary_part(rest, content_length, byte_size(rest) - content_length)
              {:ok, json_body, remaining}
            else
              # Body not yet fully received — put the separator back and wait.
              :incomplete
            end

          nil ->
            :error
        end
    end
  end

  defp dispatch_lsp_message(json_body, state) do
    case Jason.decode(json_body) do
      {:ok, %{"id" => id, "result" => result}} ->
        case Map.pop(state.pending_requests, id) do
          {nil, _} ->
            state

          {from, remaining} ->
            GenServer.reply(from, {:ok, result})
            %{state | pending_requests: remaining}
        end

      {:ok, %{"id" => id, "error" => error}} ->
        case Map.pop(state.pending_requests, id) do
          {nil, _} ->
            state

          {from, remaining} ->
            GenServer.reply(from, {:error, error})
            %{state | pending_requests: remaining}
        end

      {:ok, %{"method" => method, "id" => id} = msg} ->
        # Server-initiated request — call registered handler
        case Map.get(state.request_handlers, method) do
          nil ->
            # Default: return null for unrecognised server-initiated requests.
            resp =
              Jason.encode!(%{
                jsonrpc: "2.0",
                id: id,
                result: nil
              })

            send_to_port(state.port, resp)

          handler ->
            result = handler.(msg["params"])

            resp =
              Jason.encode!(%{
                jsonrpc: "2.0",
                id: id,
                result: result
              })

            send_to_port(state.port, resp)
        end

        %{state | server_state: :running}

      {:ok, %{"method" => _}} ->
        # Notification (no id) — update server state but no reply needed.
        %{state | server_state: :running}

      {:error, reason} ->
        Logger.warning(
          "[LSP.ServerInstance] #{state.config.name}: JSON decode error: #{inspect(reason)}"
        )

        state
    end
  end
end
