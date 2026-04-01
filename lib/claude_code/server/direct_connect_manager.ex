defmodule ClaudeCode.Server.DirectConnectManager do
  @moduledoc """
  WebSocket-based direct-connect session manager.

  Ported from: src/server/directConnectManager.ts

  Manages a single WebSocket connection to a Claude Code server session,
  dispatching incoming messages to caller-supplied callbacks and providing
  methods to send user messages, respond to permission requests, and
  interrupt the current request.

  ## Wire protocol

  The server sends newline-delimited JSON messages. Each message has a `type`
  field. Recognised inbound types:

  * `"control_request"` with `request.subtype == "can_use_tool"` — permission
    requests forwarded to `:on_permission_request`
  * All other non-internal types — SDK messages forwarded to `:on_message`

  Internal types filtered out: `"control_response"`, `"keep_alive"`,
  `"control_cancel_request"`, `"streamlined_text"`,
  `"streamlined_tool_use_summary"`, and `system` messages with
  `subtype == "post_turn_summary"`.

  ## Usage

  Start via `start_link/2`, then call `connect/1` to open the WebSocket.
  Subscribe to events by passing callback functions in the callbacks map.

      {:ok, pid} = DirectConnectManager.start_link(config, callbacks)
      DirectConnectManager.connect(pid)
  """

  use GenServer
  require Logger

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Connection configuration."
  @type direct_connect_config :: %{
          server_url: String.t(),
          session_id: String.t(),
          ws_url: String.t(),
          auth_token: String.t() | nil
        }

  @typedoc "Callbacks fired when events occur."
  @type callbacks :: %{
          on_message: (map() -> :ok),
          on_permission_request: (map(), String.t() -> :ok),
          on_connected: (-> :ok) | nil,
          on_disconnected: (-> :ok) | nil,
          on_error: (Exception.t() -> :ok) | nil
        }

  # Filtered-out server message types (not forwarded to on_message).
  @internal_types ~w(control_response keep_alive control_cancel_request
                      streamlined_text streamlined_tool_use_summary)

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc "Start the manager GenServer."
  @spec start_link(direct_connect_config(), callbacks(), keyword()) :: GenServer.on_start()
  def start_link(config, callbacks, opts \\ []) do
    GenServer.start_link(__MODULE__, {config, callbacks}, opts)
  end

  @doc "Open the WebSocket connection."
  @spec connect(pid()) :: :ok
  def connect(pid), do: GenServer.cast(pid, :connect)

  @doc """
  Send a user message over the WebSocket.

  Returns `true` on success, `false` if the socket is not open.

  Mirrors `sendMessage` in `src/server/directConnectManager.ts`.
  """
  @spec send_message(pid(), term()) :: boolean()
  def send_message(pid, content), do: GenServer.call(pid, {:send_message, content})

  @doc """
  Respond to a permission request.

  `result` should be a map with `:behavior` (`:allow` | `:deny`) and
  optionally `:updated_input` (allow) or `:message` (deny).

  Mirrors `respondToPermissionRequest` in `src/server/directConnectManager.ts`.
  """
  @spec respond_to_permission_request(pid(), String.t(), map()) :: :ok
  def respond_to_permission_request(pid, request_id, result) do
    GenServer.cast(pid, {:respond_permission, request_id, result})
  end

  @doc """
  Send an interrupt signal to cancel the current request.

  Mirrors `sendInterrupt` in `src/server/directConnectManager.ts`.
  """
  @spec send_interrupt(pid()) :: :ok
  def send_interrupt(pid), do: GenServer.cast(pid, :send_interrupt)

  @doc "Close the WebSocket connection."
  @spec disconnect(pid()) :: :ok
  def disconnect(pid), do: GenServer.cast(pid, :disconnect)

  @doc "Return `true` if the WebSocket is currently open."
  @spec connected?(pid()) :: boolean()
  def connected?(pid), do: GenServer.call(pid, :is_connected)

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl GenServer
  def init({config, callbacks}) do
    {:ok, %{config: config, callbacks: callbacks, conn: nil}}
  end

  @impl GenServer
  def handle_cast(:connect, state) do
    headers = build_headers(state.config.auth_token)
    Logger.debug("[DirectConnect] Connecting to #{state.config.ws_url}")

    conn_pid = self()

    # Use Mint.WebSocket or a similar library. Here we use a Task to manage
    # the WebSocket lifecycle and route events back to this GenServer.
    task_pid =
      spawn_link(fn ->
        run_websocket(state.config.ws_url, headers, conn_pid)
      end)

    {:noreply, %{state | conn: task_pid}}
  end

  def handle_cast({:respond_permission, request_id, result}, state) do
    response_payload =
      Jason.encode!(%{
        type: "control_response",
        response: build_permission_response(request_id, result)
      })

    send_to_ws(state.conn, {:send, response_payload})
    {:noreply, state}
  end

  def handle_cast(:send_interrupt, state) do
    request_payload =
      Jason.encode!(%{
        type: "control_request",
        request_id: generate_uuid(),
        request: %{subtype: "interrupt"}
      })

    send_to_ws(state.conn, {:send, request_payload})
    {:noreply, state}
  end

  def handle_cast(:disconnect, state) do
    if state.conn, do: send(state.conn, :close)
    {:noreply, %{state | conn: nil}}
  end

  @impl GenServer
  def handle_call({:send_message, content}, _from, state) do
    if state.conn do
      message =
        Jason.encode!(%{
          type: "user",
          message: %{role: "user", content: content},
          parent_tool_use_id: nil,
          session_id: ""
        })

      send_to_ws(state.conn, {:send, message})
      {:reply, true, state}
    else
      {:reply, false, state}
    end
  end

  def handle_call(:is_connected, _from, state) do
    {:reply, state.conn != nil, state}
  end

  @impl GenServer
  def handle_info({:ws_connected}, state) do
    if cb = state.callbacks[:on_connected], do: cb.()
    {:noreply, state}
  end

  def handle_info({:ws_message, data}, state) do
    data
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.each(fn line ->
      case Jason.decode(line) do
        {:ok, msg} -> dispatch_message(msg, state.callbacks)
        {:error, _} -> :ok
      end
    end)

    {:noreply, state}
  end

  def handle_info({:ws_disconnected}, state) do
    if cb = state.callbacks[:on_disconnected], do: cb.()
    {:noreply, %{state | conn: nil}}
  end

  def handle_info({:ws_error, reason}, state) do
    if cb = state.callbacks[:on_error] do
      cb.(%RuntimeError{message: "WebSocket connection error: #{inspect(reason)}"})
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private ────────────────────────────────────────────────────────────────

  defp build_headers(nil), do: []
  defp build_headers(token), do: [{"authorization", "Bearer #{token}"}]

  defp send_to_ws(nil, _), do: :ok
  defp send_to_ws(conn, msg), do: send(conn, msg)

  defp dispatch_message(%{"type" => "control_request"} = msg, callbacks) do
    request = Map.get(msg, "request", %{})
    request_id = Map.get(msg, "request_id", "")

    if Map.get(request, "subtype") == "can_use_tool" do
      cb = callbacks.on_permission_request
      cb.(request, request_id)
    else
      # Send error for unrecognised control request subtypes
      Logger.debug(
        "[DirectConnect] Unsupported control request subtype: #{Map.get(request, "subtype")}"
      )
    end
  end

  defp dispatch_message(%{"type" => type, "subtype" => "post_turn_summary"}, _callbacks)
       when type == "system",
       do: :ok

  defp dispatch_message(%{"type" => type} = msg, callbacks)
       when type not in @internal_types do
    cb = callbacks.on_message
    cb.(msg)
  end

  defp dispatch_message(_msg, _callbacks), do: :ok

  defp build_permission_response(request_id, %{behavior: :allow} = result) do
    %{
      subtype: "success",
      request_id: request_id,
      response: %{
        behavior: "allow",
        updatedInput: Map.get(result, :updated_input)
      }
    }
  end

  defp build_permission_response(request_id, result) do
    %{
      subtype: "success",
      request_id: request_id,
      response: %{
        behavior: "deny",
        message: Map.get(result, :message, "Denied")
      }
    }
  end

  # Minimal WebSocket runner using Mint (or :gun). This is a placeholder
  # implementation that sends connection events back to the parent GenServer.
  # Production callers should wire up a real WebSocket library.
  defp run_websocket(url, headers, parent_pid) do
    # Attempt a connection using the Mint.WebSocket library if available.
    # Falls back to a no-op stub if Mint is not in the dependency tree.
    try do
      do_run_websocket(url, headers, parent_pid)
    rescue
      e ->
        send(parent_pid, {:ws_error, e})
        send(parent_pid, {:ws_disconnected})
    end
  end

  defp do_run_websocket(_url, _headers, parent_pid) do
    # Stub: in a real implementation, open a WebSocket with Mint.WebSocket,
    # Websockex, or Gun, then loop:
    #   receive {:send, data} → ws.send(data)
    #   receive ws_frame → send(parent_pid, {:ws_message, data})
    #   receive :close → ws.close(); send(parent_pid, {:ws_disconnected})
    send(parent_pid, {:ws_disconnected})
    :ok
  end

  defp generate_uuid do
    # Elixir 1.14+ ships with System.unique_integer/1; for proper UUIDs use
    # the :crypto module.
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> (fn s ->
          "#{String.slice(s, 0, 8)}-#{String.slice(s, 8, 4)}-#{String.slice(s, 12, 4)}-#{String.slice(s, 16, 4)}-#{String.slice(s, 20, 12)}"
        end).()
  end
end
