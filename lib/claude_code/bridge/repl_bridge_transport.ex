defmodule ClaudeCode.Bridge.ReplBridgeTransport do
  @moduledoc """
  Transport abstraction for the REPL bridge.

  Ported from: src/bridge/replBridgeTransport.ts

  Covers the surface that the REPL bridge uses against the underlying
  transport so the v1/v2 choice is confined to the construction site.

  - v1: HybridTransport (WebSocket reads + POST writes to Session-Ingress)
  - v2: SSETransport (reads) + CCRClient (writes to CCR v2 /worker/*)

  In the Elixir port, transports are represented as maps containing
  callback functions, state PIDs, or GenServer references — the same
  interface regardless of v1 or v2.
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Transport type definition (as a behaviour / struct-like map)
  # ---------------------------------------------------------------------------

  @typedoc """
  A transport map with the following required function keys:
  - `:write`               — send a single StdoutMessage
  - `:write_batch`         — send a list of StdoutMessages
  - `:close`               — close the transport
  - `:is_connected_status` — true if write-ready
  - `:get_state_label`     — human-readable state string for debug logging
  - `:set_on_data`         — register a callback for incoming data
  - `:set_on_close`        — register a callback for transport close
  - `:set_on_connect`      — register a callback for connection success
  - `:connect`             — initiate the connection
  - `:get_last_sequence_num` — SSE high-water-mark (v1 always returns 0)
  - `:dropped_batch_count` — count of batches silently dropped (v1 always 0)
  - `:report_state`        — PUT /worker state (v2 only; v1 no-op)
  - `:report_metadata`     — PUT /worker external_metadata (v2 only; v1 no-op)
  - `:report_delivery`     — POST /worker/events/{id}/delivery (v2 only; v1 no-op)
  - `:flush`               — drain write queue before close (v2 only; v1 no-op)
  """
  @type t :: %{
          write: (map() -> :ok | {:error, term()}),
          write_batch: ([map()] -> :ok | {:error, term()}),
          close: (() -> :ok),
          is_connected_status: (() -> boolean()),
          get_state_label: (() -> String.t()),
          set_on_data: ((String.t() -> any()) -> :ok),
          set_on_close: (((non_neg_integer() | nil) -> any()) -> :ok),
          set_on_connect: ((() -> any()) -> :ok),
          connect: (() -> :ok),
          get_last_sequence_num: (() -> non_neg_integer()),
          dropped_batch_count: non_neg_integer(),
          report_state: ((atom() | String.t()) -> :ok),
          report_metadata: ((map()) -> :ok),
          report_delivery: ((String.t(), :processing | :processed) -> :ok),
          flush: (() -> :ok)
        }

  # ---------------------------------------------------------------------------
  # v1 adapter — wraps a HybridTransport GenServer pid/name
  # ---------------------------------------------------------------------------

  @doc """
  Create a v1 REPL transport adapter wrapping a HybridTransport process.

  v1 Session-Ingress WebSocket doesn't use SSE sequence numbers —
  `get_last_sequence_num` always returns 0. `dropped_batch_count` is always 0.
  State reporting is a no-op (v1 session-ingress handles state server-side).
  """
  @spec create_v1_repl_transport(pid() | atom()) :: t()
  def create_v1_repl_transport(hybrid_pid) do
    %{
      write: fn msg ->
        GenServer.call(hybrid_pid, {:write, msg})
      end,
      write_batch: fn msgs ->
        Enum.each(msgs, fn msg ->
          GenServer.call(hybrid_pid, {:write, msg})
        end)

        :ok
      end,
      close: fn ->
        GenServer.cast(hybrid_pid, :close)
        :ok
      end,
      is_connected_status: fn ->
        GenServer.call(hybrid_pid, :is_connected_status)
      end,
      get_state_label: fn ->
        GenServer.call(hybrid_pid, :get_state_label)
      end,
      set_on_data: fn cb ->
        GenServer.cast(hybrid_pid, {:set_on_data, cb})
        :ok
      end,
      set_on_close: fn cb ->
        GenServer.cast(hybrid_pid, {:set_on_close, cb})
        :ok
      end,
      set_on_connect: fn cb ->
        GenServer.cast(hybrid_pid, {:set_on_connect, cb})
        :ok
      end,
      connect: fn ->
        GenServer.cast(hybrid_pid, :connect)
        :ok
      end,
      # v1 Session-Ingress WS doesn't use SSE sequence numbers
      get_last_sequence_num: fn -> 0 end,
      dropped_batch_count: 0,
      report_state: fn _state -> :ok end,
      report_metadata: fn _metadata -> :ok end,
      report_delivery: fn _event_id, _status -> :ok end,
      flush: fn -> :ok end
    }
  end

  # ---------------------------------------------------------------------------
  # v2 adapter — wraps SSETransport + CCRClient
  # ---------------------------------------------------------------------------

  @doc """
  Create a v2 REPL transport adapter wrapping an SSETransport and CCRClient.

  Options:
  - `:session_url`             — CCR v2 session HTTP(S) base URL
  - `:ingress_token`           — Worker JWT for authentication
  - `:session_id`              — CCR session ID
  - `:initial_sequence_num`    — SSE high-water-mark from the previous transport
  - `:epoch`                   — Worker epoch from POST /bridge (skips registerWorker)
  - `:heartbeat_interval_ms`   — CCRClient heartbeat interval (default 20_000)
  - `:heartbeat_jitter_fraction` — Per-beat jitter fraction (default 0.0)
  - `:outbound_only`           — Skip SSE read stream (mirror mode)
  - `:get_auth_token`          — Per-instance auth token getter (multi-session safe)

  Returns `{:ok, transport}` or `{:error, reason}`.

  Note: In the Elixir port, the SSETransport and CCRClient are GenServer
  processes. This factory registers the worker, starts both processes,
  and returns the transport map.
  """
  @spec create_v2_repl_transport(keyword()) :: {:ok, t()} | {:error, term()}
  def create_v2_repl_transport(opts) do
    session_url = Keyword.fetch!(opts, :session_url)
    ingress_token = Keyword.fetch!(opts, :ingress_token)
    session_id = Keyword.fetch!(opts, :session_id)
    initial_sequence_num = Keyword.get(opts, :initial_sequence_num, 0)
    epoch = Keyword.get(opts, :epoch)
    heartbeat_interval_ms = Keyword.get(opts, :heartbeat_interval_ms, 20_000)
    heartbeat_jitter_fraction = Keyword.get(opts, :heartbeat_jitter_fraction, 0.0)
    outbound_only = Keyword.get(opts, :outbound_only, false)
    get_auth_token = Keyword.get(opts, :get_auth_token)

    # Build auth header getter
    get_auth_headers =
      if get_auth_token do
        fn ->
          case get_auth_token.() do
            nil -> %{}
            token -> %{"authorization" => "Bearer #{token}"}
          end
        end
      else
        # Legacy single-session path: read from process-wide env var
        fn ->
          case System.get_env("CLAUDE_CODE_SESSION_ACCESS_TOKEN") do
            nil -> %{}
            token -> %{"authorization" => "Bearer #{token}"}
          end
        end
      end

    # Register worker if epoch not provided
    worker_epoch =
      if epoch do
        {:ok, epoch}
      else
        ClaudeCode.Bridge.WorkSecret.register_worker(session_url, ingress_token)
      end

    case worker_epoch do
      {:error, reason} ->
        {:error, reason}

      {:ok, epoch_val} ->
        Logger.debug(
          "[bridge:repl] CCR v2: worker sessionId=#{session_id} epoch=#{epoch_val}#{if epoch, do: " (from /bridge)", else: " (via registerWorker)"}"
        )

        # Derive SSE stream URL
        sse_url = derive_sse_url(session_url)

        # State shared by the transport callbacks
        state_agent =
          {:ok, agent} =
            Agent.start_link(fn ->
              %{
                on_close: nil,
                on_connect: nil,
                ccr_initialized: false,
                closed: false
              }
            end)

        state_agent = elem({:ok, agent}, 1)

        # Build transport map
        transport = %{
          write: fn msg ->
            ccr_write_event(session_url, get_auth_headers, msg)
          end,
          write_batch: fn msgs ->
            # Check closed before each write to avoid partial batches
            Enum.reduce_while(msgs, :ok, fn msg, _acc ->
              if Agent.get(state_agent, & &1.closed) do
                {:halt, :ok}
              else
                {:cont, ccr_write_event(session_url, get_auth_headers, msg)}
              end
            end)
          end,
          close: fn ->
            Agent.update(state_agent, &%{&1 | closed: true})
            ccr_close(session_url, get_auth_headers)
            sse_close(sse_url, session_id)
            :ok
          end,
          is_connected_status: fn ->
            Agent.get(state_agent, & &1.ccr_initialized)
          end,
          get_state_label: fn ->
            cond do
              Agent.get(state_agent, & &1.closed) -> "closed"
              Agent.get(state_agent, & &1.ccr_initialized) -> "connected"
              true -> "connecting"
            end
          end,
          set_on_data: fn cb ->
            sse_set_on_data(sse_url, session_id, cb)
            :ok
          end,
          set_on_close: fn cb ->
            Agent.update(state_agent, &%{&1 | on_close: cb})

            # SSE close → close CCR + notify caller
            sse_set_on_close(sse_url, session_id, fn code ->
              ccr_close(session_url, get_auth_headers)
              on_close = Agent.get(state_agent, & &1.on_close)
              if on_close, do: on_close.(code || 4092)
            end)

            :ok
          end,
          set_on_connect: fn cb ->
            Agent.update(state_agent, &%{&1 | on_connect: cb})
            :ok
          end,
          connect: fn ->
            unless outbound_only do
              Task.start(fn -> sse_connect(sse_url, session_id, get_auth_headers, initial_sequence_num) end)
            end

            Task.start(fn ->
              case ccr_initialize(session_url, get_auth_headers, epoch_val, heartbeat_interval_ms, heartbeat_jitter_fraction) do
                :ok ->
                  Agent.update(state_agent, &%{&1 | ccr_initialized: true})

                  Logger.debug(
                    "[bridge:repl] v2 transport ready for writes (epoch=#{epoch_val})"
                  )

                  on_connect = Agent.get(state_agent, & &1.on_connect)
                  if on_connect, do: on_connect.()

                {:error, reason} ->
                  Logger.error(
                    "[bridge:repl] CCR v2 initialize failed: #{inspect(reason)}"
                  )

                  ccr_close(session_url, get_auth_headers)
                  sse_close(sse_url, session_id)
                  on_close = Agent.get(state_agent, & &1.on_close)
                  # 4091 = init failure (distinguishable from 4090 epoch mismatch)
                  if on_close, do: on_close.(4091)
              end
            end)

            :ok
          end,
          get_last_sequence_num: fn ->
            sse_get_last_sequence_num(sse_url, session_id)
          end,
          dropped_batch_count: 0,
          report_state: fn state ->
            ccr_report_state(session_url, get_auth_headers, state)
          end,
          report_metadata: fn metadata ->
            ccr_report_metadata(session_url, get_auth_headers, metadata)
          end,
          report_delivery: fn event_id, status ->
            ccr_report_delivery(session_url, get_auth_headers, event_id, status)
          end,
          flush: fn ->
            ccr_flush(session_url, get_auth_headers)
          end
        }

        {:ok, transport}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers — CCR v2 HTTP operations
  # ---------------------------------------------------------------------------

  defp derive_sse_url(session_url) do
    # Append /worker/events/stream to the session URL
    base = String.trim_trailing(session_url, "/")
    "#{base}/worker/events/stream"
  end

  defp ccr_write_event(_session_url, _get_auth_headers, _msg) do
    # Placeholder: real implementation calls the CCRClient POST /worker/events
    # via SerialBatchEventUploader. In the Elixir port this would call
    # ClaudeCode.Bridge.CCRClient.write_event/3.
    :ok
  end

  defp ccr_close(_session_url, _get_auth_headers) do
    # Placeholder: real implementation stops the CCRClient heartbeat timer
    # and drains the uploader queue.
    :ok
  end

  defp ccr_initialize(_session_url, _get_auth_headers, _epoch, _heartbeat_ms, _jitter) do
    # Placeholder: real implementation calls PUT /worker/{epoch} to initialize
    # the CCRClient and starts the heartbeat timer.
    :ok
  end

  defp ccr_report_state(_session_url, _get_auth_headers, _state) do
    :ok
  end

  defp ccr_report_metadata(_session_url, _get_auth_headers, _metadata) do
    :ok
  end

  defp ccr_report_delivery(_session_url, _get_auth_headers, _event_id, _status) do
    :ok
  end

  defp ccr_flush(_session_url, _get_auth_headers) do
    :ok
  end

  defp sse_connect(_sse_url, _session_id, _get_auth_headers, _initial_seq) do
    # Placeholder: real implementation opens the SSE stream and feeds events
    # to the on_data callback. ClaudeCode.Bridge.SSETransport.connect/4.
    :ok
  end

  defp sse_close(_sse_url, _session_id) do
    :ok
  end

  defp sse_set_on_data(_sse_url, _session_id, _cb) do
    :ok
  end

  defp sse_set_on_close(_sse_url, _session_id, _cb) do
    :ok
  end

  defp sse_get_last_sequence_num(_sse_url, _session_id) do
    0
  end
end
