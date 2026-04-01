defmodule ClaudeCode.MCP.Transport.SSE do
  @moduledoc """
  Server-Sent Events (SSE) transport for MCP servers.

  Implements the MCP SSE transport specification:
  - Connects to the server's SSE endpoint via HTTP GET.
  - The server pushes JSON-RPC messages as SSE events down that stream.
  - Client sends JSON-RPC requests via HTTP POST to the endpoint URL obtained
    from the first `endpoint` SSE event.

  ## Protocol overview (from the MCP spec)

    1. Client opens a persistent GET to `url` with `Accept: text/event-stream`.
    2. Server immediately sends an `endpoint` event whose data is the URL for
       posting messages (may be relative).
    3. Client POSTs JSON-RPC requests to that endpoint.
    4. Server sends responses and notifications as SSE `message` events.

  ## SSE event framing

  SSE events are formatted as:
      event: <name>\\ndata: <payload>\\n\\n
  Blank-line-terminated.  Multiple `data:` lines are joined with `\\n`.

  ## Owner contract

  The `owner` pid receives:
    - `{:mcp_message, parsed_message}` — decoded JSON-RPC message
    - `{:mcp_closed}` — SSE stream ended
    - `{:mcp_error, reason}` — parse or protocol error

  ## Request timeout

  Individual HTTP POST requests have a 60-second timeout (matching the TS source
  constant `MCP_REQUEST_TIMEOUT_MS`).  The SSE GET is intentionally left without
  a timeout because it is a long-lived stream.
  """

  use GenServer, restart: :transient

  require Logger

  alias ClaudeCode.MCP.Protocol

  # 60 s — mirrors MCP_REQUEST_TIMEOUT_MS in the TS source
  @request_timeout_ms 60_000

  @type option ::
          {:url, String.t()}
          | {:owner, pid()}
          | {:headers, [{String.t(), String.t()}]}
          | {:access_token, String.t() | nil}

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Start the SSE transport.

  Required options:
    - `:url`   — base URL of the MCP SSE endpoint
    - `:owner` — pid to receive decoded messages

  Optional:
    - `:headers`      — extra HTTP headers for every request
    - `:access_token` — Bearer token injected into Authorization header
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Send a JSON-RPC message to the server via HTTP POST."
  @spec send_message(pid(), map()) :: :ok | {:error, term()}
  def send_message(pid, message) do
    GenServer.call(pid, {:send, message}, @request_timeout_ms + 5_000)
  end

  @doc "Stop the transport."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    GenServer.stop(pid, :normal, 5_000)
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    url = Keyword.fetch!(opts, :url)
    owner = Keyword.fetch!(opts, :owner)
    headers = Keyword.get(opts, :headers, [])
    access_token = Keyword.get(opts, :access_token)

    base_headers = build_base_headers(access_token, headers)

    state = %{
      url: url,
      owner: owner,
      headers: base_headers,
      # The endpoint URL for posting requests (set by first SSE `endpoint` event)
      post_url: nil,
      # SSE buffer for partial events
      sse_buf: "",
      # Accumulate current SSE event fields
      event_type: nil,
      event_data_lines: [],
      # Pending callers waiting for a POST response
      pending: %{},
      # Task ref for the SSE connection task
      sse_task: nil
    }

    # Start SSE connection in a separate task so init/1 returns quickly
    {:ok, state, {:continue, :connect_sse}}
  end

  @impl GenServer
  def handle_continue(:connect_sse, state) do
    task = Task.async(fn -> stream_sse(state.url, state.headers, self()) end)
    {:noreply, %{state | sse_task: task}}
  end

  @impl GenServer
  def handle_call({:send, message}, from, %{post_url: nil} = state) do
    # Post URL not yet established — queue caller with a wait
    # Store caller in a one-shot pending keyed by :waiting_for_endpoint
    pending = Map.put(state.pending, {:waiting, from}, message)
    {:noreply, %{state | pending: pending}}
  end

  def handle_call({:send, message}, _from, state) do
    result = do_post(state.post_url, state.headers, message)
    {:reply, result, state}
  end

  @impl GenServer
  # SSE stream data from the streaming task
  def handle_info({:sse_data, data}, state) do
    state = process_sse_chunk(state, data)
    {:noreply, state}
  end

  # SSE stream ended
  def handle_info({:sse_closed}, state) do
    Logger.debug("[MCP SSE] Stream closed for #{state.url}")
    send(state.owner, {:mcp_closed})
    {:stop, :normal, state}
  end

  # SSE stream error
  def handle_info({:sse_error, reason}, state) do
    Logger.error("[MCP SSE] Stream error: #{inspect(reason)}")
    send(state.owner, {:mcp_error, reason})
    {:stop, {:error, reason}, state}
  end

  # Task exit
  def handle_info({ref, _result}, state) when is_reference(ref) do
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, :normal}, state) do
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, reason}, state) do
    Logger.error("[MCP SSE] Task died: #{inspect(reason)}")
    send(state.owner, {:mcp_error, reason})
    {:stop, {:error, reason}, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    if state.sse_task, do: Task.shutdown(state.sse_task, :brutal_kill)
    :ok
  end

  # ── SSE parsing ────────────────────────────────────────────────────────────

  # Process raw bytes from the SSE stream, accumulate into events.
  defp process_sse_chunk(state, data) do
    combined = state.sse_buf <> data
    # SSE events are separated by blank lines (\\n\\n or \\r\\n\\r\\n)
    {events, rest} = split_sse_events(combined)
    state = %{state | sse_buf: rest}
    Enum.reduce(events, state, &handle_sse_event/2)
  end

  # Split on blank-line boundaries; return {[event_blocks], remainder}
  defp split_sse_events(data) do
    parts = String.split(data, ~r/\r?\n\r?\n/)
    # Last part is incomplete if data does not end with blank line
    {complete, [partial]} = Enum.split(parts, length(parts) - 1)
    {complete, partial}
  end

  # Parse one SSE event block (a sequence of "field: value\\n" lines)
  defp handle_sse_event(block, state) do
    lines = String.split(block, ~r/\r?\n/)

    {type, data_lines} =
      Enum.reduce(lines, {nil, []}, fn line, {type, data} ->
        cond do
          String.starts_with?(line, "event:") ->
            ev = line |> String.trim_leading("event:") |> String.trim()
            {ev, data}

          String.starts_with?(line, "data:") ->
            d = line |> String.trim_leading("data:") |> String.trim()
            {type, data ++ [d]}

          String.starts_with?(line, ":") ->
            # Comment line — ignore
            {type, data}

          true ->
            {type, data}
        end
      end)

    payload = Enum.join(data_lines, "\n")

    dispatch_sse_event(state, type || "message", payload)
  end

  # Dispatch a complete SSE event
  #
  # SECURITY: validate same-origin before accepting the endpoint URL to prevent
  # an attacker-controlled MCP server from redirecting our POST requests to an
  # arbitrary internal host (cross-origin SSE endpoint injection / SSRF).
  defp dispatch_sse_event(state, "endpoint", url_data) do
    raw = String.trim(url_data)
    post_url = resolve_url(state.url, raw)

    case validate_same_origin(state.url, post_url) do
      :ok ->
        Logger.debug("[MCP SSE] Received endpoint: #{post_url}")
        state = %{state | post_url: post_url}
        flush_pending(state)

      {:error, reason} ->
        Logger.error(
          "[MCP SSE] Rejected cross-origin endpoint from #{state.url}: " <>
            "#{post_url} — #{reason}"
        )

        send(state.owner, {:mcp_error, {:cross_origin_endpoint, reason}})
        state
    end
  end

  defp dispatch_sse_event(state, "message", data) do
    case Protocol.decode(data) do
      {:ok, parsed} ->
        send(state.owner, {:mcp_message, parsed})
        state

      {:error, reason} ->
        Logger.warning("[MCP SSE] Failed to decode message: #{inspect(reason)}")
        send(state.owner, {:mcp_error, reason})
        state
    end
  end

  defp dispatch_sse_event(state, event_type, _data) do
    Logger.debug("[MCP SSE] Unknown event type: #{event_type}")
    state
  end

  defp flush_pending(%{pending: pending, post_url: post_url} = state) when map_size(pending) > 0 do
    Enum.each(pending, fn {{:waiting, from}, message} ->
      result = do_post(post_url, state.headers, message)
      GenServer.reply(from, result)
    end)

    %{state | pending: %{}}
  end

  defp flush_pending(state), do: state

  # ── HTTP helpers ───────────────────────────────────────────────────────────

  # Issue a POST with a 60-second timeout
  defp do_post(url, headers, message) do
    with {:ok, body} <- Jason.encode(message) do
      post_headers =
        [
          {"content-type", "application/json"},
          {"accept", "application/json, text/event-stream"}
        ] ++ headers

      case :httpc.request(
             :post,
             {String.to_charlist(url), to_httpc_headers(post_headers),
              ~c"application/json", body},
             [{:timeout, @request_timeout_ms}],
             []
           ) do
        {:ok, {{_version, status, _phrase}, _headers, _body}} when status in 200..299 ->
          :ok

        {:ok, {{_version, status, phrase}, _headers, body}} ->
          {:error, {:http_error, status, to_string(phrase), to_string(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp to_httpc_headers(headers) do
    Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
  end

  defp build_base_headers(nil, extra), do: extra

  defp build_base_headers(token, extra) do
    [{"authorization", "Bearer #{token}"} | extra]
  end

  # Validate that `endpoint_url` shares the same origin (scheme + host + port)
  # as `base_url`.  Relative paths resolved against the base are always
  # same-origin by construction; only absolute URLs that introduce a different
  # host or scheme need to be rejected.
  defp validate_same_origin(base_url, endpoint_url) do
    base = URI.parse(base_url)
    ep = URI.parse(endpoint_url)

    base_scheme = base.scheme || "https"
    ep_scheme = ep.scheme || "https"

    base_port = base.port || default_port(base_scheme)
    ep_port = ep.port || default_port(ep_scheme)

    cond do
      base_scheme != ep_scheme ->
        {:error, "scheme mismatch: #{base_scheme} vs #{ep_scheme}"}

      base.host != ep.host ->
        {:error, "host mismatch: #{base.host} vs #{ep.host}"}

      base_port != ep_port ->
        {:error, "port mismatch: #{base_port} vs #{ep_port}"}

      true ->
        :ok
    end
  end

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80
  defp default_port(_), do: nil

  # Resolve a possibly-relative URL against the base URL
  defp resolve_url(base, "/" <> _ = absolute_path) do
    base_uri = URI.parse(base)
    port_str = if base_uri.port, do: ":#{base_uri.port}", else: ""
    "#{base_uri.scheme}://#{base_uri.host}#{port_str}#{absolute_path}"
  end

  defp resolve_url(_base, "http" <> _ = url), do: url

  defp resolve_url(base, relative) do
    # Append relative to the base URL's directory
    base_dir = base |> String.split("/") |> Enum.drop(-1) |> Enum.join("/")
    "#{base_dir}/#{relative}"
  end

  # ── SSE streaming via httpc ────────────────────────────────────────────────

  # Run in a Task; streams bytes and forwards to owning GenServer
  defp stream_sse(url, headers, server_pid) do
    sse_headers =
      [{"accept", "text/event-stream"} | headers]
      |> Enum.reject(fn {k, _} -> String.downcase(k) == "accept" and k != "accept" end)

    request_headers = to_httpc_headers(sse_headers)

    # Use httpc streaming so we get incremental data
    case :httpc.request(
           :get,
           {String.to_charlist(url), request_headers},
           # No timeout on GET — it is a long-lived stream
           [],
           [{:sync, false}, {:stream, :self}]
         ) do
      {:ok, request_id} ->
        collect_stream(request_id, server_pid)

      {:error, reason} ->
        send(server_pid, {:sse_error, reason})
    end
  end

  defp collect_stream(request_id, server_pid) do
    receive do
      {:http, {^request_id, :stream_start, _headers}} ->
        collect_stream(request_id, server_pid)

      {:http, {^request_id, :stream, data}} ->
        send(server_pid, {:sse_data, data})
        collect_stream(request_id, server_pid)

      {:http, {^request_id, :stream_end, _headers}} ->
        send(server_pid, {:sse_closed})

      {:http, {^request_id, {:error, reason}}} ->
        send(server_pid, {:sse_error, reason})
    after
      # Never timeout — SSE is long-lived; we exit only when closed
      :infinity -> :ok
    end
  end
end
