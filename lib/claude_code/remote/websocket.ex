defmodule ClaudeCode.Remote.WebSocket do
  @moduledoc """
  WebSocket client for connecting to CCR sessions.

  Connects to `wss://api.anthropic.com/v1/sessions/ws/{session_id}/subscribe`
  and streams `SDKMessage` frames to the caller.

  ## Protocol

  1. Connect with `Authorization: Bearer <token>` header
  2. Receive a stream of JSON-encoded SDK messages
  3. Send `control_response` / `control_request` JSON frames

  ## Reconnection

  - Permanent close codes (4003 unauthorized) → no reconnect, notify caller
  - 4001 (session not found) → retry up to 3 times with linear backoff
    (can be transient during compaction)
  - Other closes → exponential backoff, up to 5 attempts
  - Force reconnect: zero the counter and reconnect immediately

  ## Ping keepalive

  A ping is sent every 30 seconds to prevent idle timeout. The server sends
  pong frames that are silently consumed.
  """

  use GenServer

  import Bitwise

  require Logger

  @reconnect_delay_ms 2_000
  @max_reconnect_attempts 5
  @ping_interval_ms 30_000
  @max_session_not_found_retries 3

  # WebSocket close codes that indicate the server definitively ended the session.
  @permanent_close_codes MapSet.new([4003])

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type callback_opts :: %{
          optional(:on_message) => (map() -> any()),
          optional(:on_connected) => (-> any()),
          optional(:on_close) => (-> any()),
          optional(:on_reconnecting) => (-> any()),
          optional(:on_error) => (Exception.t() -> any())
        }

  # ---------------------------------------------------------------------------
  # State
  # ---------------------------------------------------------------------------

  defstruct [
    :session_id,
    :org_uuid,
    :get_access_token,
    :callbacks,
    :ws_pid,
    :ping_timer,
    state: :closed,
    reconnect_attempts: 0,
    session_not_found_retries: 0
  ]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Start the WebSocket GenServer."
  @spec start_link(String.t(), String.t(), (-> String.t()), callback_opts()) ::
          GenServer.on_start()
  def start_link(session_id, org_uuid, get_access_token, callbacks) do
    GenServer.start_link(__MODULE__, {session_id, org_uuid, get_access_token, callbacks})
  end

  @doc "Send a `control_response` JSON map to the session."
  @spec send_control_response(GenServer.server(), map()) :: :ok | {:error, :not_connected}
  def send_control_response(server, response) do
    GenServer.call(server, {:send, response})
  end

  @doc "Send a `control_request` (e.g. interrupt) to the session."
  @spec send_control_request(GenServer.server(), map()) :: :ok | {:error, :not_connected}
  def send_control_request(server, request_inner) do
    request = %{
      "type" => "control_request",
      "request_id" => generate_uuid(),
      "request" => request_inner
    }

    GenServer.call(server, {:send, request})
  end

  @doc "Check if the WebSocket is currently connected."
  @spec connected?(GenServer.server()) :: boolean()
  def connected?(server), do: GenServer.call(server, :connected?)

  @doc "Close the WebSocket and stop the GenServer."
  @spec close(GenServer.server()) :: :ok
  def close(server), do: GenServer.cast(server, :close)

  @doc "Force a reconnect (useful when subscription becomes stale after container restart)."
  @spec reconnect(GenServer.server()) :: :ok
  def reconnect(server), do: GenServer.cast(server, :force_reconnect)

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init({session_id, org_uuid, get_access_token, callbacks}) do
    state = %__MODULE__{
      session_id: session_id,
      org_uuid: org_uuid,
      get_access_token: get_access_token,
      callbacks: callbacks
    }

    # Connect immediately on start
    send(self(), :connect)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:connect, %{state: :closed} = s) do
    s = do_connect(s)
    {:noreply, s}
  end

  def handle_info(:connect, s) do
    # Already connecting or connected
    {:noreply, s}
  end

  def handle_info(:ping, %{state: :connected, ws_pid: ws_pid} = s) when is_pid(ws_pid) do
    # Send WebSocket ping frame via Gun or Mint/WebSockex process
    send(ws_pid, :ping)
    {:noreply, s}
  end

  def handle_info(:ping, s), do: {:noreply, s}

  def handle_info({:ws_message, data}, s) when is_binary(data) do
    handle_ws_message(data, s)
    {:noreply, s}
  end

  def handle_info({:ws_connected, ws_pid}, s) do
    Logger.debug("[remote:ws] Connected session_id=#{s.session_id}")
    ping_timer = schedule_ping()
    s = %{s | state: :connected, ws_pid: ws_pid, ping_timer: ping_timer,
              reconnect_attempts: 0, session_not_found_retries: 0}
    invoke_callback(s.callbacks, :on_connected)
    {:noreply, s}
  end

  def handle_info({:ws_closed, code}, s) do
    Logger.debug("[remote:ws] Closed code=#{code} session_id=#{s.session_id}")
    cancel_ping(s.ping_timer)
    s = %{s | state: :closed, ws_pid: nil, ping_timer: nil}
    s = handle_close_code(code, s)
    {:noreply, s}
  end

  def handle_info({:ws_error, reason}, s) do
    err = %RuntimeError{message: "WebSocket error: #{inspect(reason)}"}
    Logger.warning("[remote:ws] Error session_id=#{s.session_id}: #{inspect(reason)}")
    invoke_callback(s.callbacks, :on_error, err)
    {:noreply, s}
  end

  def handle_info({:reconnect_after, delay_ms}, s) do
    Process.send_after(self(), :connect, delay_ms)
    {:noreply, s}
  end

  @impl GenServer
  def handle_call({:send, message}, _from, %{state: :connected, ws_pid: ws_pid} = s)
      when is_pid(ws_pid) do
    json = Jason.encode!(message)
    send(ws_pid, {:send_text, json})
    {:reply, :ok, s}
  end

  def handle_call({:send, _message}, _from, s) do
    {:reply, {:error, :not_connected}, s}
  end

  def handle_call(:connected?, _from, s) do
    {:reply, s.state == :connected, s}
  end

  @impl GenServer
  def handle_cast(:close, s) do
    cancel_ping(s.ping_timer)
    if is_pid(s.ws_pid), do: send(s.ws_pid, :close)
    {:stop, :normal, %{s | state: :closed, ws_pid: nil, ping_timer: nil}}
  end

  def handle_cast(:force_reconnect, s) do
    cancel_ping(s.ping_timer)
    if is_pid(s.ws_pid), do: send(s.ws_pid, :close)
    s = %{s | state: :closed, ws_pid: nil, ping_timer: nil,
              reconnect_attempts: 0, session_not_found_retries: 0}
    Process.send_after(self(), :connect, 500)
    {:noreply, s}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp do_connect(s) do
    base_url =
      Application.get_env(:claude_code, :api_base_url, "https://api.anthropic.com")
      |> String.replace("https://", "wss://")
      |> String.replace("http://", "ws://")

    url =
      "#{base_url}/v1/sessions/ws/#{s.session_id}/subscribe?organization_uuid=#{s.org_uuid}"

    access_token = s.get_access_token.()

    Logger.debug("[remote:ws] Connecting to #{url}")

    parent = self()

    # Spawn a lightweight process that owns the WebSocket connection.
    # We use :gun or a simple :gen_tcp + HTTP upgrade depending on availability.
    # This implementation uses a Task that holds the connection and forwards
    # messages back to the GenServer.
    ws_pid =
      spawn_link(fn ->
        run_websocket_connection(url, access_token, parent)
      end)

    %{s | state: :connecting, ws_pid: ws_pid}
  end

  defp run_websocket_connection(url, access_token, parent) do
    # Parse URL
    uri = URI.parse(url)
    host = uri.host
    port = uri.port || if(String.starts_with?(url, "wss://"), do: 443, else: 80)
    path = uri.path <> if(uri.query, do: "?" <> uri.query, else: "")

    headers = [
      {"Authorization", "Bearer #{access_token}"},
      {"anthropic-version", "2023-06-01"},
      {"Upgrade", "websocket"},
      {"Connection", "Upgrade"},
      {"Sec-WebSocket-Version", "13"},
      {"Sec-WebSocket-Key", Base.encode64(:crypto.strong_rand_bytes(16))}
    ]

    ssl_opts = if String.starts_with?(url, "wss://"), do: [:binary, {:ssl_verify, :verify_peer}], else: [:binary]

    case :gun.open(to_charlist(host), port, %{protocols: [:http], transport: if(port == 443, do: :tls, else: :tcp)}) do
      {:ok, conn_pid} ->
        {:ok, _} = :gun.await_up(conn_pid, 10_000)
        stream_ref = :gun.ws_upgrade(conn_pid, to_charlist(path), headers)

        receive do
          {:gun_upgrade, ^conn_pid, ^stream_ref, ["websocket"], _headers} ->
            send(parent, {:ws_connected, self()})
            ws_loop(conn_pid, stream_ref, parent)

          {:gun_response, ^conn_pid, ^stream_ref, _, status, _headers} ->
            :gun.close(conn_pid)
            send(parent, {:ws_closed, status})

          {:gun_error, ^conn_pid, ^stream_ref, reason} ->
            :gun.close(conn_pid)
            send(parent, {:ws_error, reason})
        after
          15_000 ->
            :gun.close(conn_pid)
            send(parent, {:ws_closed, 1001})
        end

      {:error, reason} ->
        send(parent, {:ws_error, reason})
    end
  end

  defp ws_loop(conn_pid, stream_ref, parent) do
    receive do
      {:gun_ws, ^conn_pid, ^stream_ref, {:text, data}} ->
        send(parent, {:ws_message, data})
        ws_loop(conn_pid, stream_ref, parent)

      {:gun_ws, ^conn_pid, ^stream_ref, {:close, code, _reason}} ->
        :gun.close(conn_pid)
        send(parent, {:ws_closed, code})

      {:gun_down, ^conn_pid, _, _, _} ->
        send(parent, {:ws_closed, 1006})

      {:send_text, data} ->
        :gun.ws_send(conn_pid, stream_ref, {:text, data})
        ws_loop(conn_pid, stream_ref, parent)

      :ping ->
        :gun.ws_send(conn_pid, stream_ref, :ping)
        ws_loop(conn_pid, stream_ref, parent)

      :close ->
        :gun.ws_send(conn_pid, stream_ref, :close)
        :gun.close(conn_pid)
    after
      60_000 ->
        :gun.close(conn_pid)
        send(parent, {:ws_closed, 1001})
    end
  end

  defp handle_close_code(code, s) when code in [4003] do
    # Permanent close — server definitively ended the session
    Logger.debug("[remote:ws] Permanent close code=#{code}, not reconnecting")
    invoke_callback(s.callbacks, :on_close)
    s
  end

  defp handle_close_code(4001, s) do
    retries = s.session_not_found_retries + 1
    s = %{s | session_not_found_retries: retries}

    if retries > @max_session_not_found_retries do
      Logger.debug("[remote:ws] 4001 retry budget exhausted, not reconnecting")
      invoke_callback(s.callbacks, :on_close)
      s
    else
      delay = @reconnect_delay_ms * retries
      Logger.debug("[remote:ws] 4001 retry #{retries}/#{@max_session_not_found_retries} in #{delay}ms")
      invoke_callback(s.callbacks, :on_reconnecting)
      Process.send_after(self(), :connect, delay)
      s
    end
  end

  defp handle_close_code(_code, s) do
    if s.reconnect_attempts < @max_reconnect_attempts do
      s = %{s | reconnect_attempts: s.reconnect_attempts + 1}
      Logger.debug("[remote:ws] Reconnect attempt #{s.reconnect_attempts}/#{@max_reconnect_attempts}")
      invoke_callback(s.callbacks, :on_reconnecting)
      Process.send_after(self(), :connect, @reconnect_delay_ms)
      s
    else
      Logger.debug("[remote:ws] Reconnect attempts exhausted, not reconnecting")
      invoke_callback(s.callbacks, :on_close)
      s
    end
  end

  defp handle_ws_message(data, s) do
    case Jason.decode(data) do
      {:ok, %{"type" => _} = msg} ->
        invoke_callback(s.callbacks, :on_message, msg)

      {:ok, other} ->
        Logger.debug("[remote:ws] Ignoring message without type: #{inspect(other)}")

      {:error, reason} ->
        Logger.warning("[remote:ws] Failed to parse message: #{inspect(reason)}")
    end
  end

  defp schedule_ping do
    Process.send_after(self(), :ping, @ping_interval_ms)
  end

  defp cancel_ping(nil), do: :ok
  defp cancel_ping(ref), do: Process.cancel_timer(ref)

  defp invoke_callback(callbacks, key, arg \\ nil) do
    case Map.get(callbacks, key) do
      f when is_function(f, 0) and arg == nil -> f.()
      f when is_function(f, 1) and arg != nil -> f.(arg)
      _ -> :ok
    end
  end

  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<a::8, b::4, c::4, d::4, e::12>> =
        <<String.to_integer(String.slice(hex, 0, 8), 16)::32,
          String.to_integer(String.slice(hex, 8, 4), 16)::16,
          String.to_integer(String.slice(hex, 12, 4), 16)::16,
          String.to_integer(String.slice(hex, 16, 4), 16)::16,
          String.to_integer(String.slice(hex, 20, 12), 16)::48>>

      "#{:io_lib.format("~8.16.0b", [a])}-#{:io_lib.format("~4.16.0b", [b])}-4#{:io_lib.format("~3.16.0b", [c])}-#{:io_lib.format("~4.16.0b", [bor(band(d, 0x3FFF), 0x8000)])}-#{:io_lib.format("~12.16.0b", [e])}"
      |> IO.iodata_to_binary()
    end)
  end
end
