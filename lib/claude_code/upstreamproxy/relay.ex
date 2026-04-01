defmodule ClaudeCode.UpstreamProxy.Relay do
  import Bitwise
  @moduledoc """
  CONNECT-over-WebSocket relay for CCR upstreamproxy.

  Ported from: src/upstreamproxy/relay.ts

  Listens on a localhost TCP port, accepts HTTP CONNECT requests from
  curl/gh/kubectl/etc, and tunnels the bytes over a WebSocket connection to
  the CCR upstreamproxy endpoint.

  The CCR server-side terminates the tunnel, MITMs TLS, injects
  org-configured credentials (e.g. DD-API-KEY), and forwards to the real
  upstream.

  ## Protobuf chunk encoding

  Bytes are wrapped in `UpstreamProxyChunk` protobuf messages
  (`message UpstreamProxyChunk { bytes data = 1; }`). The wire format is
  hand-encoded here to avoid a runtime protobuf dependency:

      tag = (field_number << 3) | wire_type = (1 << 3) | 2 = 0x0a
      followed by varint-encoded length, followed by the bytes.

  ## Usage

      {:ok, relay} = Relay.start(ws_url: "wss://...", session_id: "sid", token: "tok")
      # relay.port is the ephemeral port
      Relay.stop(relay)
  """

  require Logger

  @max_chunk_bytes 512 * 1024
  @ping_interval_ms 30_000

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "A running relay instance."
  @type relay :: %{port: non_neg_integer(), stop: (-> :ok)}

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Start the relay.

  Options:
  * `:ws_url`     – WebSocket URL of the CCR upstreamproxy endpoint
  * `:session_id` – CCR session identifier (used to build the Basic auth header)
  * `:token`      – session token (used for both Proxy-Authorization and WS Bearer)

  Returns `{:ok, relay}` where `relay.port` is the ephemeral TCP port that
  proxy clients should connect to.

  Mirrors `startUpstreamProxyRelay` in `src/upstreamproxy/relay.ts`.
  """
  @spec start(keyword()) :: {:ok, relay()} | {:error, term()}
  def start(opts) do
    ws_url = Keyword.fetch!(opts, :ws_url)
    session_id = Keyword.fetch!(opts, :session_id)
    token = Keyword.fetch!(opts, :token)

    auth_header =
      "Basic " <> Base.encode64("#{session_id}:#{token}")

    ws_auth_header = "Bearer #{token}"

    {:ok, listen_sock} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_ip, port}} = :inet.sockname(listen_sock)

    acceptor_pid =
      spawn_link(fn -> accept_loop(listen_sock, ws_url, auth_header, ws_auth_header) end)

    relay = %{
      port: port,
      stop: fn ->
        Process.exit(acceptor_pid, :kill)
        :gen_tcp.close(listen_sock)
        :ok
      end
    }

    Logger.debug("[upstreamproxy] relay listening on 127.0.0.1:#{port}")
    {:ok, relay}
  rescue
    e -> {:error, e}
  end

  @doc """
  Stop a running relay.

  Mirrors the `stop` function in `src/upstreamproxy/relay.ts`.
  """
  @spec stop(relay()) :: :ok
  def stop(%{stop: stop_fn}), do: stop_fn.()

  # ── Protobuf chunk encoding ────────────────────────────────────────────────

  @doc """
  Encode a binary as an `UpstreamProxyChunk` protobuf message.

  Mirrors `encodeChunk` in `src/upstreamproxy/relay.ts`.
  """
  @spec encode_chunk(binary()) :: binary()
  def encode_chunk(data) when is_binary(data) do
    len = byte_size(data)
    varint = encode_varint(len)
    <<0x0A>> <> varint <> data
  end

  @doc """
  Decode an `UpstreamProxyChunk` protobuf message.

  Returns `{:ok, data}` or `:error` on a malformed message.
  An empty binary is returned as `{:ok, <<>>}` (keepalive semantics).

  Mirrors `decodeChunk` in `src/upstreamproxy/relay.ts`.
  """
  @spec decode_chunk(binary()) :: {:ok, binary()} | :error
  def decode_chunk(<<>>), do: {:ok, <<>>}

  def decode_chunk(<<0x0A, rest::binary>>) do
    case decode_varint(rest) do
      {:ok, len, remaining} when byte_size(remaining) >= len ->
        {:ok, binary_part(remaining, 0, len)}

      _ ->
        :error
    end
  end

  def decode_chunk(_), do: :error

  # ── Private ────────────────────────────────────────────────────────────────

  defp accept_loop(listen_sock, ws_url, auth_header, ws_auth_header) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, client_sock} ->
        spawn(fn ->
          handle_client(client_sock, ws_url, auth_header, ws_auth_header)
        end)

        accept_loop(listen_sock, ws_url, auth_header, ws_auth_header)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.debug("[upstreamproxy] accept error: #{inspect(reason)}")
        accept_loop(listen_sock, ws_url, auth_header, ws_auth_header)
    end
  end

  defp handle_client(sock, ws_url, auth_header, ws_auth_header) do
    state = %{
      connect_buf: <<>>,
      pending: [],
      ws_open: false,
      established: false,
      closed: false,
      ws_pid: nil,
      pinger: nil
    }

    handle_client_loop(sock, state, ws_url, auth_header, ws_auth_header)
  end

  # Accumulate CONNECT header, then open tunnel.
  defp handle_client_loop(sock, state, ws_url, auth_header, ws_auth_header) do
    case :gen_tcp.recv(sock, 0) do
      {:ok, data} ->
        cond do
          state.ws_pid == nil ->
            # Phase 1: accumulating CONNECT header
            buf = state.connect_buf <> data

            case :binary.match(buf, "\r\n\r\n") do
              :nomatch when byte_size(buf) > 8192 ->
                :gen_tcp.send(sock, "HTTP/1.1 400 Bad Request\r\n\r\n")
                :gen_tcp.close(sock)

              :nomatch ->
                handle_client_loop(sock, %{state | connect_buf: buf}, ws_url, auth_header, ws_auth_header)

              {pos, _} ->
                req_head = binary_part(buf, 0, pos)
                trailing = binary_part(buf, pos + 4, byte_size(buf) - pos - 4)
                first_line = req_head |> String.split("\r\n") |> List.first("")

                case Regex.run(~r/^CONNECT\s+(\S+)\s+HTTP\/1\.[01]$/i, first_line) do
                  nil ->
                    :gen_tcp.send(sock, "HTTP/1.1 405 Method Not Allowed\r\n\r\n")
                    :gen_tcp.close(sock)

                  [_, _target] ->
                    pending = if byte_size(trailing) > 0, do: [trailing], else: []
                    new_state = %{state | connect_buf: <<>>, pending: pending}
                    open_tunnel(sock, new_state, first_line, ws_url, auth_header, ws_auth_header)
                end
            end

          not state.ws_open ->
            # Phase 2a: WS handshake in progress, buffer
            new_state = %{state | pending: state.pending ++ [data]}
            handle_client_loop(sock, new_state, ws_url, auth_header, ws_auth_header)

          true ->
            # Phase 2b: tunnel open, forward to WS
            forward_to_ws(state.ws_pid, data)
            handle_client_loop(sock, state, ws_url, auth_header, ws_auth_header)
        end

      {:error, _reason} ->
        cleanup(state)
        :gen_tcp.close(sock)
    end
  end

  defp open_tunnel(sock, state, connect_line, ws_url, auth_header, ws_auth_header) do
    # Spawn a WebSocket worker that relays back to this process.
    parent = self()
    ws_pid =
      spawn(fn ->
        ws_worker(parent, sock, ws_url, ws_auth_header, connect_line, auth_header, state.pending)
      end)

    new_state = %{state | ws_pid: ws_pid}
    monitor_tunnel(sock, new_state, ws_url, auth_header, ws_auth_header)
  end

  # Wait for ws_open / ws messages from the WS worker.
  defp monitor_tunnel(sock, state, ws_url, auth_header, ws_auth_header) do
    receive do
      :ws_open ->
        new_state = %{state | ws_open: true}
        handle_client_loop(sock, new_state, ws_url, auth_header, ws_auth_header)

      {:ws_data, payload} when byte_size(payload) > 0 ->
        :gen_tcp.send(sock, payload)
        monitor_tunnel(sock, %{state | established: true}, ws_url, auth_header, ws_auth_header)

      :ws_closed ->
        :gen_tcp.close(sock)

      {:ws_error, msg} ->
        Logger.debug("[upstreamproxy] ws error: #{msg}")
        unless state.established do
          :gen_tcp.send(sock, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
        end
        :gen_tcp.close(sock)

      {:client_data, data} ->
        if state.ws_open do
          forward_to_ws(state.ws_pid, data)
        end
        monitor_tunnel(sock, state, ws_url, auth_header, ws_auth_header)
    end
  end

  defp forward_to_ws(ws_pid, data) when is_pid(ws_pid) do
    chunks =
      step = max(@max_chunk_bytes, 1)
      last = :erlang.max(0, byte_size(data) - 1)
      for off <- 0..last//step,
          off < byte_size(data) do
        len = min(@max_chunk_bytes, byte_size(data) - off)
        encode_chunk(binary_part(data, off, len))
      end

    Enum.each(chunks, fn chunk -> send(ws_pid, {:send_ws, chunk}) end)
  end

  defp forward_to_ws(_, _), do: :ok

  defp cleanup(_state), do: :ok

  # Minimal WS worker stub. A real implementation would use Mint.WebSocket
  # or a similar library to open a WebSocket, send the initial CONNECT head,
  # flush pending bytes, and relay frames.
  defp ws_worker(parent, _sock, _ws_url, _ws_auth_header, _connect_line, _auth_header, _pending) do
    send(parent, {:ws_error, "WebSocket not implemented in stub"})
    pinger_loop(parent, _ws_url)
  end

  defp pinger_loop(parent, _ws_url) do
    receive do
      {:send_ws, _chunk} ->
        # Would forward over the open WebSocket connection
        pinger_loop(parent, _ws_url)

      :close ->
        send(parent, :ws_closed)
    after
      @ping_interval_ms ->
        # Send keepalive: encode_chunk(<<>>)
        pinger_loop(parent, _ws_url)
    end
  end

  defp encode_varint(0), do: <<0>>

  defp encode_varint(n) when n > 0 do
    encode_varint_acc(n, <<>>)
  end

  defp encode_varint_acc(0, acc), do: acc

  defp encode_varint_acc(n, acc) when n <= 0x7F do
    acc <> <<n>>
  end

  defp encode_varint_acc(n, acc) do
    encode_varint_acc(n >>> 7, acc <> <<(n &&& 0x7F) ||| 0x80>>)
  end

  defp decode_varint(bin), do: decode_varint_acc(bin, 0, 0)

  defp decode_varint_acc(<<b, rest::binary>>, acc, shift) when shift <= 28 do
    acc = acc ||| (b &&& 0x7F) <<< shift

    if (b &&& 0x80) == 0 do
      {:ok, acc, rest}
    else
      decode_varint_acc(rest, acc, shift + 7)
    end
  end

  defp decode_varint_acc(_, _, _), do: :error
end
