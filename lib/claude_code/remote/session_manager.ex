defmodule ClaudeCode.Remote.SessionManager do
  @moduledoc """
  Remote session manager GenServer.

  Manages a single active CCR remote session:
  - Owns the WebSocket subscription for receiving messages from CCR
  - Sends user messages to CCR via HTTP POST
  - Handles permission request / response flow
  - Forwards converted `SDKMessage` frames to the caller via callbacks

  ## Lifecycle

  1. `start_link/3` → registers, starts the WebSocket, calls `on_connected`
  2. `send_message/2` → POSTs a user message to the session events API
  3. `respond_to_permission/3` → sends a `control_response` over WebSocket
  4. `interrupt/1` → sends interrupt `control_request` over WebSocket
  5. `disconnect/1` → closes WebSocket, stops GenServer

  ## Permission flow

  When CCR sends `control_request{subtype: can_use_tool}`, the manager:
  1. Stores the pending request by `request_id`
  2. Calls `on_permission_request` callback so the UI can show the dialog
  3. On `respond_to_permission`, sends `control_response` and removes the entry
  4. If `control_cancel_request` arrives, calls `on_permission_cancelled` callback

  ## Viewer-only mode

  When `viewer_only: true`, the manager connects but Ctrl+C/Escape do NOT send
  interrupt signals. Used by `claude assistant` to observe a session without
  interfering with it.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Remote.{MessageAdapter, PermissionBridge, WebSocket}

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type session_config :: %{
          required(:session_id) => String.t(),
          required(:get_access_token) => (-> String.t()),
          required(:org_uuid) => String.t(),
          optional(:has_initial_prompt) => boolean(),
          optional(:viewer_only) => boolean()
        }

  @type callbacks :: %{
          required(:on_message) => (map() -> any()),
          required(:on_permission_request) => (map(), String.t() -> any()),
          optional(:on_permission_cancelled) => (String.t(), String.t() | nil -> any()),
          optional(:on_connected) => (-> any()),
          optional(:on_disconnected) => (-> any()),
          optional(:on_reconnecting) => (-> any()),
          optional(:on_error) => (Exception.t() -> any())
        }

  # ---------------------------------------------------------------------------
  # State
  # ---------------------------------------------------------------------------

  defstruct [
    :config,
    :callbacks,
    :ws_pid,
    # %{request_id => request_map}
    pending_permissions: %{}
  ]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Start the session manager and connect to CCR."
  @spec start_link(session_config(), callbacks(), keyword()) :: GenServer.on_start()
  def start_link(config, callbacks, opts \\ []) do
    GenServer.start_link(__MODULE__, {config, callbacks}, opts)
  end

  @doc "Send a user message to the remote session via HTTP POST."
  @spec send_message(GenServer.server(), map(), keyword()) :: {:ok, boolean()}
  def send_message(server, content, opts \\ []) do
    GenServer.call(server, {:send_message, content, opts})
  end

  @doc "Respond to a pending permission request."
  @spec respond_to_permission(
          GenServer.server(),
          String.t(),
          PermissionBridge.permission_response()
        ) :: :ok | {:error, :not_found}
  def respond_to_permission(server, request_id, response) do
    GenServer.call(server, {:respond_to_permission, request_id, response})
  end

  @doc "Send an interrupt signal to cancel the current request."
  @spec interrupt(GenServer.server()) :: :ok
  def interrupt(server), do: GenServer.cast(server, :interrupt)

  @doc "Check if the WebSocket is connected."
  @spec connected?(GenServer.server()) :: boolean()
  def connected?(server), do: GenServer.call(server, :connected?)

  @doc "Return the session ID."
  @spec session_id(GenServer.server()) :: String.t()
  def session_id(server), do: GenServer.call(server, :session_id)

  @doc "Disconnect and stop the session manager."
  @spec disconnect(GenServer.server()) :: :ok
  def disconnect(server), do: GenServer.cast(server, :disconnect)

  @doc "Force-reconnect the WebSocket (e.g. after container restart)."
  @spec reconnect(GenServer.server()) :: :ok
  def reconnect(server), do: GenServer.cast(server, :reconnect)

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init({config, callbacks}) do
    parent = self()

    ws_callbacks = %{
      on_message: fn msg -> send(parent, {:ws_message, msg}) end,
      on_connected: fn -> send(parent, :ws_connected) end,
      on_close: fn -> send(parent, :ws_closed) end,
      on_reconnecting: fn -> send(parent, :ws_reconnecting) end,
      on_error: fn err -> send(parent, {:ws_error, err}) end
    }

    {:ok, ws_pid} =
      WebSocket.start_link(
        config.session_id,
        config.org_uuid,
        config.get_access_token,
        ws_callbacks
      )

    state = %__MODULE__{
      config: config,
      callbacks: callbacks,
      ws_pid: ws_pid
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_info({:ws_message, msg}, state) do
    state = dispatch_message(msg, state)
    {:noreply, state}
  end

  def handle_info(:ws_connected, state) do
    Logger.debug("[remote:manager] Connected session_id=#{state.config.session_id}")
    invoke_callback(state.callbacks, :on_connected)
    {:noreply, state}
  end

  def handle_info(:ws_closed, state) do
    Logger.debug("[remote:manager] Disconnected session_id=#{state.config.session_id}")
    invoke_callback(state.callbacks, :on_disconnected)
    {:noreply, state}
  end

  def handle_info(:ws_reconnecting, state) do
    Logger.debug("[remote:manager] Reconnecting session_id=#{state.config.session_id}")
    invoke_callback(state.callbacks, :on_reconnecting)
    {:noreply, state}
  end

  def handle_info({:ws_error, err}, state) do
    Logger.warning("[remote:manager] Error: #{inspect(err)}")
    invoke_callback(state.callbacks, :on_error, err)
    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:send_message, content, _opts}, _from, state) do
    result = send_event_to_session(state.config.session_id, content, state.config)
    {:reply, {:ok, result}, state}
  end

  def handle_call({:respond_to_permission, request_id, response}, _from, state) do
    case Map.pop(state.pending_permissions, request_id) do
      {nil, _} ->
        Logger.warning(
          "[remote:manager] No pending permission request id=#{request_id}"
        )
        {:reply, {:error, :not_found}, state}

      {_request, new_pending} ->
        control_response = PermissionBridge.format_response(request_id, response)
        WebSocket.send_control_response(state.ws_pid, control_response)

        Logger.debug(
          "[remote:manager] Sent permission response id=#{request_id} behavior=#{elem(response, 0)}"
        )

        {:reply, :ok, %{state | pending_permissions: new_pending}}
    end
  end

  def handle_call(:connected?, _from, state) do
    result = WebSocket.connected?(state.ws_pid)
    {:reply, result, state}
  end

  def handle_call(:session_id, _from, state) do
    {:reply, state.config.session_id, state}
  end

  @impl GenServer
  def handle_cast(:interrupt, state) do
    if not Map.get(state.config, :viewer_only, false) do
      WebSocket.send_control_request(state.ws_pid, %{"subtype" => "interrupt"})
    end

    {:noreply, state}
  end

  def handle_cast(:disconnect, state) do
    WebSocket.close(state.ws_pid)
    {:stop, :normal, %{state | pending_permissions: %{}}}
  end

  def handle_cast(:reconnect, state) do
    WebSocket.reconnect(state.ws_pid)
    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # Private: message dispatch
  # ---------------------------------------------------------------------------

  defp dispatch_message(%{"type" => "control_request"} = request, state) do
    handle_control_request(request, state)
  end

  defp dispatch_message(%{"type" => "control_cancel_request"} = msg, state) do
    request_id = msg["request_id"]
    {pending_request, new_pending} = Map.pop(state.pending_permissions, request_id)
    tool_use_id = pending_request && pending_request["tool_use_id"]

    Logger.debug("[remote:manager] Permission request cancelled id=#{request_id}")

    invoke_callback(state.callbacks, :on_permission_cancelled, request_id, tool_use_id)
    %{state | pending_permissions: new_pending}
  end

  defp dispatch_message(%{"type" => "control_response"}, state) do
    Logger.debug("[remote:manager] Received control_response (acknowledgment)")
    state
  end

  defp dispatch_message(msg, state) do
    # Forward SDK messages via the message adapter
    case MessageAdapter.convert(msg) do
      {:message, converted} ->
        invoke_callback(state.callbacks, :on_message, converted)

      {:stream_event, event} ->
        invoke_callback(state.callbacks, :on_message, event)

      :ignored ->
        :ok
    end

    state
  end

  defp handle_control_request(%{"request_id" => request_id, "request" => inner} = _req, state) do
    case inner["subtype"] do
      "can_use_tool" ->
        Logger.debug(
          "[remote:manager] Permission request tool=#{inner["tool_name"]} id=#{request_id}"
        )

        new_pending = Map.put(state.pending_permissions, request_id, inner)
        invoke_callback(state.callbacks, :on_permission_request, inner, request_id)
        %{state | pending_permissions: new_pending}

      unknown_subtype ->
        # Send error response so server doesn't hang waiting for a reply
        Logger.debug(
          "[remote:manager] Unsupported control_request subtype=#{unknown_subtype}"
        )

        error_response = %{
          "type" => "control_response",
          "response" => %{
            "subtype" => "error",
            "request_id" => request_id,
            "error" => "Unsupported control request subtype: #{unknown_subtype}"
          }
        }

        WebSocket.send_control_response(state.ws_pid, error_response)
        state
    end
  end

  defp handle_control_request(_req, state), do: state

  # ---------------------------------------------------------------------------
  # Private: HTTP send
  # ---------------------------------------------------------------------------

  defp send_event_to_session(session_id, content, config) do
    access_token = config.get_access_token.()
    base_url = Application.get_env(:claude_code, :api_base_url, "https://api.anthropic.com")
    url = "#{base_url}/v1/sessions/#{session_id}/events"

    body = Jason.encode!(%{"events" => [%{"type" => "user", "message" => content}]})

    headers = [
      {"Authorization", "Bearer #{access_token}"},
      {"Content-Type", "application/json"},
      {"anthropic-version", "2023-06-01"},
      {"x-organization-uuid", config.org_uuid}
    ]

    case Req.post(url, body: body, headers: headers, receive_timeout: 15_000) do
      {:ok, %{status: s}} when s in [200, 204] -> true
      {:ok, %{status: s}} ->
        Logger.warning("[remote:manager] Send event failed status=#{s}")
        false
      {:error, reason} ->
        Logger.warning("[remote:manager] Send event failed: #{inspect(reason)}")
        false
    end
  end

  defp invoke_callback(callbacks, key, arg1 \\ nil, arg2 \\ nil) do
    case Map.get(callbacks, key) do
      f when is_function(f, 0) -> f.()
      f when is_function(f, 1) and not is_nil(arg1) -> f.(arg1)
      f when is_function(f, 2) and not is_nil(arg1) -> f.(arg1, arg2)
      _ -> :ok
    end
  end
end
