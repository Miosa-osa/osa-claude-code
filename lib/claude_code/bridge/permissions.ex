defmodule ClaudeCode.Bridge.Permissions do
  @moduledoc """
  Permission forwarding for bridge sessions.

  When a session child process emits a `control_request` with subtype
  `can_use_tool`, the bridge must forward that request to the claude.ai
  web UI via the sessions events API. The web UI presents an approval dialog
  and POSTs a `control_response` back, which the bridge then delivers to the
  child process via stdin.

  This module tracks pending permission requests and manages the
  request/response lifecycle.

  ## Lifecycle

  1. Session runner receives `control_request` from child stdout
  2. Calls `register_request/3` to track it
  3. Calls `send_to_server/4` to POST the request to the sessions API
  4. Server delivers `control_response` via WebSocket
  5. Calls `handle_response/2` which:
     - Looks up the pending request by `request_id`
     - Resolves the waiting caller's task
     - Removes the request from the pending map
  6. Session runner delivers the response to the child process stdin

  ## Cleanup

  If a session ends before a permission response arrives,
  `cancel_all_requests/1` drops all pending requests (the child is dead,
  the server will time out the requests on its own).
  """

  require Logger

  alias ClaudeCode.Bridge.Transport

  @type request_id :: String.t()
  @type tool_name :: String.t()
  @type permission_response :: %{
          required(:behavior) => :allow | :deny,
          optional(:updated_input) => map(),
          optional(:updated_permissions) => list(map()),
          optional(:message) => String.t()
        }

  @type pending_request :: %{
          request_id: request_id(),
          tool_name: tool_name(),
          input: map(),
          tool_use_id: String.t(),
          description: String.t(),
          waiter: pid() | nil
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Register a pending permission request. Returns the request map.

  `waiter_pid` (optional) will be sent `{:permission_response, request_id, response}`
  when the response arrives. Pass `nil` if the caller uses a different delivery
  mechanism (e.g. a task that polls the GenServer).
  """
  @spec register_request(map(), GenServer.server(), pid() | nil) :: :ok
  def register_request(request, server, waiter_pid \\ nil) do
    GenServer.call(server, {:register, request, waiter_pid})
  end

  @doc """
  Handle an incoming permission response from the server.

  Looks up the pending request, notifies the waiter, and removes the
  entry from the pending map.

  Returns `{:ok, response_for_child}` with the formatted response map ready
  to be written to the session child's stdin, or `{:error, :not_found}` if
  there is no matching pending request (stale / already resolved).
  """
  @spec handle_response(map(), GenServer.server()) ::
          {:ok, map()} | {:error, :not_found}
  def handle_response(control_response, server) do
    GenServer.call(server, {:handle_response, control_response})
  end

  @doc """
  Cancel all pending requests (called on session teardown).
  Returns the list of cancelled request IDs.
  """
  @spec cancel_all(GenServer.server()) :: [request_id()]
  def cancel_all(server) do
    GenServer.call(server, :cancel_all)
  end

  @doc """
  Send a `control_request` event to the server so the web UI can show an
  approval dialog.

  `session_id` and `session_token` identify and authenticate the target session.
  `request` is the raw control_request map emitted by the child process.
  `transport` is the bridge HTTP transport (used for the events API POST).
  """
  @spec send_to_server(map(), String.t(), String.t(), module()) ::
          :ok | {:error, term()}
  def send_to_server(request, session_id, session_token, transport \\ Transport) do
    # The bridge forwards the exact control_request as received from the child,
    # wrapped in the events API's `events` array format.
    event = %{
      "type" => "control_request",
      "request_id" => request["request_id"],
      "request" => request["request"]
    }

    transport.send_session_event(session_id, event, session_token)
  end

  @doc """
  Format a permission response for delivery to the session child via stdin.

  Wraps the behavior/updatedInput/message fields in the `control_response`
  structure the child process expects.
  """
  @spec format_response_for_child(String.t(), permission_response()) :: map()
  def format_response_for_child(request_id, response) do
    inner =
      case response do
        %{behavior: :allow} = r ->
          base = %{
            "behavior" => "allow",
            "updatedInput" => Map.get(r, :updated_input, %{})
          }

          case Map.get(r, :updated_permissions) do
            nil -> base
            perms -> Map.put(base, "updatedPermissions", perms)
          end

        %{behavior: :deny} = r ->
          %{
            "behavior" => "deny",
            "message" => Map.get(r, :message, "")
          }
      end

    %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "success",
        "request_id" => request_id,
        "response" => inner
      }
    }
  end

  # ---------------------------------------------------------------------------
  # GenServer (embedded, not standalone — instantiated per bridge session)
  # ---------------------------------------------------------------------------

  defmodule State do
    @moduledoc false
    defstruct pending: %{}
  end

  use GenServer

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %State{}, opts)
  end

  @impl GenServer
  def init(state), do: {:ok, state}

  @impl GenServer
  def handle_call({:register, request, waiter_pid}, _from, state) do
    request_id = request["request_id"]
    inner = request["request"] || %{}

    entry = %{
      request_id: request_id,
      tool_name: inner["tool_name"],
      input: inner["input"] || %{},
      tool_use_id: inner["tool_use_id"],
      description: inner["description"] || inner["tool_name"] || "unknown",
      waiter: waiter_pid
    }

    Logger.debug(
      "[bridge:permissions] Registered permission request request_id=#{request_id} tool=#{entry.tool_name}"
    )

    new_pending = Map.put(state.pending, request_id, entry)
    {:reply, :ok, %{state | pending: new_pending}}
  end

  @impl GenServer
  def handle_call({:handle_response, control_response}, _from, state) do
    response = control_response["response"] || %{}
    request_id = response["request_id"]

    case Map.pop(state.pending, request_id) do
      {nil, _} ->
        Logger.warning(
          "[bridge:permissions] Received response for unknown request_id=#{request_id}"
        )

        {:reply, {:error, :not_found}, state}

      {entry, new_pending} ->
        Logger.debug(
          "[bridge:permissions] Handling response for request_id=#{request_id} behavior=#{inspect(response["response"]["behavior"])}"
        )

        # Notify waiter if registered
        if is_pid(entry.waiter) and Process.alive?(entry.waiter) do
          send(entry.waiter, {:permission_response, request_id, response})
        end

        {:reply, {:ok, control_response}, %{state | pending: new_pending}}
    end
  end

  @impl GenServer
  def handle_call(:cancel_all, _from, state) do
    ids = Map.keys(state.pending)

    # Notify any waiters that the request was cancelled
    Enum.each(state.pending, fn {request_id, entry} ->
      if is_pid(entry.waiter) and Process.alive?(entry.waiter) do
        send(entry.waiter, {:permission_cancelled, request_id})
      end
    end)

    Logger.debug("[bridge:permissions] Cancelled #{length(ids)} pending permission requests")
    {:reply, ids, %{state | pending: %{}}}
  end
end
