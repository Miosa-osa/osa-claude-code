defmodule ClaudeCode.CLI.StructuredIO do
  @moduledoc """
  Structured NDJSON message reader/writer for SDK (pipe/stream) mode.

  Ported from: src/cli/structuredIO.ts

  In SDK mode the CLI reads a stream of newline-delimited JSON messages from
  stdin and writes messages to stdout.  The TypeScript `StructuredIO` class
  manages:
  - Line-by-line JSON parsing of the input stream
  - Routing `control_response` messages to matching pending `control_request`
    promises
  - Emitting outbound messages through a single drain loop so that
    `control_request` messages cannot overtake queued stream events

  In Elixir we model this as a GenServer that holds pending requests in a
  map (keyed by `request_id`) and yields parsed messages to callers via
  `GenServer.call/3`.

  ## Message types consumed from stdin

      %{type: "user", ...}
      %{type: "assistant", ...}
      %{type: "system", ...}
      %{type: "control_request", request_id: ..., request: ...}
      %{type: "control_response", response: %{request_id: ..., ...}}
      %{type: "keep_alive"}
      %{type: "update_environment_variables", variables: map()}

  ## Message types written to stdout

      %{type: "control_request", ...}
      %{type: "control_cancel_request", request_id: ...}
      %{type: "stream_event", ...}

  All outbound messages are NDJSON-safe encoded (U+2028/U+2029 escaped).
  """

  use GenServer

  require Logger

  alias ClaudeCode.CLI.NdjsonSafeStringify

  @max_resolved_tool_use_ids 1000

  # ── Types ──────────────────────────────────────────────────────────────

  @type pending_request :: %{
          request_id: String.t(),
          request: map(),
          from: GenServer.from()
        }

  # ── State ──────────────────────────────────────────────────────────────

  defmodule State do
    @moduledoc false
    defstruct pending_requests: %{},
              resolved_tool_use_ids: [],
              input_closed: false,
              on_control_request_sent: nil,
              on_control_request_resolved: nil,
              unexpected_response_callback: nil,
              replay_user_messages: false,
              message_queue: :queue.new()

    @type t :: %__MODULE__{}
  end

  # ── GenServer lifecycle ────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  @impl GenServer
  def init(opts) do
    state = %State{
      replay_user_messages: opts[:replay_user_messages] || false
    }

    # Start the stdin reader task
    if opts[:start_reader] != false do
      Task.start_link(fn -> read_stdin(self()) end)
    end

    {:ok, state}
  end

  # ── Callbacks ─────────────────────────────────────────────────────────

  @impl GenServer
  def handle_call({:write, message}, _from, state) do
    line = NdjsonSafeStringify.ndjson_safe_stringify(message)
    IO.write(:stdio, line <> "\n")
    {:reply, :ok, state}
  end

  def handle_call({:send_control_request, request, request_id}, from, state) do
    message = %{
      type: "control_request",
      request_id: request_id,
      request: request
    }

    IO.write(:stdio, NdjsonSafeStringify.ndjson_safe_stringify(message) <> "\n")

    if state.on_control_request_sent do
      state.on_control_request_sent.(message)
    end

    pending = %{request_id: request_id, request: message, from: from}
    new_pending = Map.put(state.pending_requests, request_id, pending)

    {:noreply, %State{state | pending_requests: new_pending}}
  end

  def handle_call(:get_pending_permission_requests, _from, state) do
    requests =
      state.pending_requests
      |> Map.values()
      |> Enum.filter(fn p ->
        get_in(p, [:request, :request, :subtype]) == "can_use_tool"
      end)
      |> Enum.map(& &1.request)

    {:reply, requests, state}
  end

  def handle_call({:set_on_control_request_sent, callback}, _from, state) do
    {:reply, :ok, %State{state | on_control_request_sent: callback}}
  end

  def handle_call({:set_on_control_request_resolved, callback}, _from, state) do
    {:reply, :ok, %State{state | on_control_request_resolved: callback}}
  end

  def handle_call({:set_unexpected_response_callback, callback}, _from, state) do
    {:reply, :ok, %State{state | unexpected_response_callback: callback}}
  end

  def handle_call({:inject_control_response, response}, _from, state) do
    request_id = get_in(response, [:response, :request_id])

    case request_id && Map.get(state.pending_requests, request_id) do
      nil ->
        {:reply, :ok, state}

      pending ->
        # Cancel the SDK consumer's canUseTool callback
        cancel_msg = %{type: "control_cancel_request", request_id: request_id}
        IO.write(:stdio, NdjsonSafeStringify.ndjson_safe_stringify(cancel_msg) <> "\n")

        result =
          case response.response[:subtype] do
            "error" -> {:error, response.response[:error]}
            _ -> {:ok, response.response[:response]}
          end

        GenServer.reply(pending.from, result)

        new_pending = Map.delete(state.pending_requests, request_id)
        new_state = track_resolved_tool_use_id(state, pending.request)

        {:reply, :ok, %State{new_state | pending_requests: new_pending}}
    end
  end

  def handle_call({:prepend_user_message, content}, _from, state) do
    msg = %{
      type: "user",
      session_id: "",
      message: %{role: "user", content: content},
      parent_tool_use_id: nil
    }

    line = Jason.encode!(msg) <> "\n"

    # Push to the front of the message queue
    new_queue = :queue.cons(line, state.message_queue)

    {:reply, :ok, %State{state | message_queue: new_queue}}
  end

  @impl GenServer
  def handle_info({:stdin_line, line}, state) do
    case process_line(line, state) do
      {:message, msg, new_state} ->
        # Enqueue inbound message for callers polling via next_message/1
        new_queue = :queue.in(msg, new_state.message_queue)
        {:noreply, %State{new_state | message_queue: new_queue}}

      {:skip, new_state} ->
        {:noreply, new_state}

      {:error, new_state} ->
        {:noreply, new_state}
    end
  end

  def handle_info(:stdin_closed, state) do
    # Reject all pending requests
    Enum.each(state.pending_requests, fn {_id, pending} ->
      GenServer.reply(pending.from, {:error, "Stream closed before response received"})
    end)

    {:noreply, %State{state | input_closed: true, pending_requests: %{}}}
  end

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Write a message to stdout as an NDJSON line.
  """
  @spec write(GenServer.server(), map()) :: :ok
  def write(server \\ __MODULE__, message) do
    GenServer.call(server, {:write, message})
  end

  @doc """
  Send a control_request and block until the matching control_response arrives.

  Returns `{:ok, response_payload}` or `{:error, reason}`.
  """
  @spec send_control_request(GenServer.server(), map(), String.t()) ::
          {:ok, term()} | {:error, term()}
  def send_control_request(server \\ __MODULE__, request, request_id \\ nil) do
    rid = request_id || generate_request_id()
    GenServer.call(server, {:send_control_request, request, rid}, :infinity)
  end

  @doc """
  Return all pending `can_use_tool` control requests.
  """
  @spec get_pending_permission_requests(GenServer.server()) :: [map()]
  def get_pending_permission_requests(server \\ __MODULE__) do
    GenServer.call(server, :get_pending_permission_requests)
  end

  @doc """
  Register a callback invoked when a `control_request` is sent to stdout.
  """
  @spec set_on_control_request_sent(GenServer.server(), function() | nil) :: :ok
  def set_on_control_request_sent(server \\ __MODULE__, callback) do
    GenServer.call(server, {:set_on_control_request_sent, callback})
  end

  @doc """
  Register a callback invoked when a `control_response` arrives from the SDK
  consumer.
  """
  @spec set_on_control_request_resolved(GenServer.server(), function() | nil) :: :ok
  def set_on_control_request_resolved(server \\ __MODULE__, callback) do
    GenServer.call(server, {:set_on_control_request_resolved, callback})
  end

  @doc """
  Register a callback for unexpected `control_response` messages (ones that
  do not match any pending request).
  """
  @spec set_unexpected_response_callback(GenServer.server(), function() | nil) :: :ok
  def set_unexpected_response_callback(server \\ __MODULE__, callback) do
    GenServer.call(server, {:set_unexpected_response_callback, callback})
  end

  @doc """
  Inject a `control_response` directly (used by the bridge to feed
  permission responses from claude.ai).
  """
  @spec inject_control_response(GenServer.server(), map()) :: :ok
  def inject_control_response(server \\ __MODULE__, response) do
    GenServer.call(server, {:inject_control_response, response})
  end

  @doc """
  Queue a user message to be yielded before the next message from stdin.
  """
  @spec prepend_user_message(GenServer.server(), String.t()) :: :ok
  def prepend_user_message(server \\ __MODULE__, content) do
    GenServer.call(server, {:prepend_user_message, content})
  end

  # ── Private helpers ────────────────────────────────────────────────────

  @spec read_stdin(pid()) :: :ok
  defp read_stdin(parent) do
    :io.setopts(encoding: :latin1)
    do_read_stdin(parent, "")
  end

  @spec do_read_stdin(pid(), String.t()) :: :ok
  defp do_read_stdin(parent, buffer) do
    case IO.read(:stdio, :line) do
      :eof ->
        if buffer != "" do
          send(parent, {:stdin_line, buffer})
        end

        send(parent, :stdin_closed)
        :ok

      {:error, _reason} ->
        send(parent, :stdin_closed)
        :ok

      line when is_binary(line) ->
        trimmed = String.trim_trailing(line, "\n")
        send(parent, {:stdin_line, trimmed})
        do_read_stdin(parent, "")
    end
  end

  @spec process_line(String.t(), State.t()) ::
          {:message, map(), State.t()} | {:skip, State.t()} | {:error, State.t()}
  defp process_line("", state), do: {:skip, state}

  defp process_line(line, state) do
    case Jason.decode(line) do
      {:ok, message} ->
        route_message(message, state)

      {:error, _reason} ->
        Logger.error("Error parsing stdin line: #{inspect(line)}")
        {:skip, state}
    end
  end

  @spec route_message(map(), State.t()) ::
          {:message, map(), State.t()} | {:skip, State.t()} | {:error, State.t()}
  defp route_message(%{"type" => "keep_alive"}, state) do
    {:skip, state}
  end

  defp route_message(%{"type" => "update_environment_variables", "variables" => vars}, state) do
    Enum.each(vars, fn {k, v} -> System.put_env(k, v) end)
    Logger.debug("[structured_io] applied update_environment_variables: #{Map.keys(vars) |> Enum.join(", ")}")
    {:skip, state}
  end

  defp route_message(%{"type" => "control_response"} = msg, state) do
    request_id = get_in(msg, ["response", "request_id"])

    case request_id && Map.get(state.pending_requests, request_id) do
      nil ->
        # Check if already resolved (duplicate delivery)
        tool_use_id = get_in(msg, ["response", "response", "toolUseID"])

        if tool_use_id && tool_use_id in state.resolved_tool_use_ids do
          Logger.debug("Ignoring duplicate control_response for already-resolved toolUseID=#{tool_use_id}")
          {:skip, state}
        else
          if state.unexpected_response_callback do
            state.unexpected_response_callback.(msg)
          end

          {:skip, state}
        end

      pending ->
        result =
          case get_in(msg, ["response", "subtype"]) do
            "error" -> {:error, get_in(msg, ["response", "error"])}
            _ -> {:ok, get_in(msg, ["response", "response"])}
          end

        GenServer.reply(pending.from, result)

        # Notify bridge if this resolved a can_use_tool request
        if get_in(pending, [:request, :request, :subtype]) == "can_use_tool" &&
             state.on_control_request_resolved do
          state.on_control_request_resolved.(request_id)
        end

        new_state = track_resolved_tool_use_id(state, pending.request)
        new_pending = Map.delete(new_state.pending_requests, request_id)
        new_state = %State{new_state | pending_requests: new_pending}

        if state.replay_user_messages do
          {:message, msg, new_state}
        else
          {:skip, new_state}
        end
    end
  end

  defp route_message(%{"type" => type} = msg, state)
       when type in ["user", "assistant", "system", "control_request"] do
    {:message, msg, state}
  end

  defp route_message(%{"type" => type}, state) do
    Logger.warning("Ignoring unknown message type: #{type}")
    {:skip, state}
  end

  defp route_message(_msg, state) do
    {:skip, state}
  end

  @spec track_resolved_tool_use_id(State.t(), map()) :: State.t()
  defp track_resolved_tool_use_id(state, request) do
    tool_use_id = get_in(request, [:request, :tool_use_id])

    if tool_use_id do
      ids = [tool_use_id | state.resolved_tool_use_ids]

      ids =
        if length(ids) > @max_resolved_tool_use_ids do
          Enum.take(ids, @max_resolved_tool_use_ids)
        else
          ids
        end

      %State{state | resolved_tool_use_ids: ids}
    else
      state
    end
  end

  @spec generate_request_id() :: String.t()
  defp generate_request_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
