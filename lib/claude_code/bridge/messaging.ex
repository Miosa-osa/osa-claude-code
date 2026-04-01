defmodule ClaudeCode.Bridge.Messaging do
  @moduledoc """
  Message handling for the bridge transport layer.

  Implements the ingress routing, echo-deduplication, and server-initiated
  control-request handling described in `bridgeMessaging.ts`.

  ## Message flow

  Inbound (server → bridge):
  - `user` messages are forwarded to the session runner
  - `control_request` messages are handled inline (initialize, set_model,
    set_permission_mode, interrupt, set_max_thinking_tokens)
  - `control_response` messages carry permission decisions and are forwarded
    to the permission handler

  Outbound (bridge → server):
  - `control_response` with `subtype: "success"` is the reply to every
    `control_request`

  ## Echo deduplication

  When the bridge posts a message, the server echoes it back over the
  WebSocket. To avoid double-processing, outbound UUIDs are tracked in a
  bounded ring buffer (`BoundedUUIDSet`). Inbound messages whose UUID
  appears in that set are silently dropped.

  A second ring buffer tracks already-forwarded inbound UUIDs. This catches
  the case where the server replays history after a transport reconnect.
  """

  import Bitwise

  require Logger

  # Maximum entries in each UUID ring buffer.
  @ring_capacity 128

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type message :: map()
  @type control_request :: map()
  @type control_response :: map()

  # ---------------------------------------------------------------------------
  # BoundedUUIDSet — O(1) add/has, evicts oldest when full
  # ---------------------------------------------------------------------------

  defmodule BoundedUUIDSet do
    @moduledoc false

    defstruct capacity: 128, ring: {}, set: MapSet.new(), write_idx: 0

    @type t :: %__MODULE__{
            capacity: pos_integer(),
            ring: tuple(),
            set: MapSet.t(),
            write_idx: non_neg_integer()
          }

    @spec new(pos_integer()) :: t()
    def new(capacity) do
      %__MODULE__{
        capacity: capacity,
        ring: List.to_tuple(List.duplicate(nil, capacity)),
        set: MapSet.new(),
        write_idx: 0
      }
    end

    @spec add(t(), String.t()) :: t()
    def add(%__MODULE__{} = s, uuid) do
      if MapSet.member?(s.set, uuid) do
        s
      else
        evicted = elem(s.ring, s.write_idx)

        new_set =
          if is_binary(evicted) do
            MapSet.delete(s.set, evicted)
          else
            s.set
          end

        new_ring = put_elem(s.ring, s.write_idx, uuid)
        new_set = MapSet.put(new_set, uuid)
        next_idx = rem(s.write_idx + 1, s.capacity)

        %{s | ring: new_ring, set: new_set, write_idx: next_idx}
      end
    end

    @spec member?(t(), String.t()) :: boolean()
    def member?(%__MODULE__{set: set}, uuid), do: MapSet.member?(set, uuid)

    @spec clear(t()) :: t()
    def clear(%__MODULE__{capacity: cap}) do
      new(cap)
    end
  end

  # ---------------------------------------------------------------------------
  # Message parsing and routing
  # ---------------------------------------------------------------------------

  @doc """
  Parse a raw JSON string received from the bridge WebSocket and route it.

  Returns one of:
  - `{:inbound_message, msg}` — a user-type SDK message to forward to session
  - `{:control_request, req}` — a server-initiated control request
  - `{:control_response, resp}` — a permission decision from the server
  - `{:echo, uuid}` — a message we sent echoed back (drop it)
  - `{:duplicate_inbound, uuid}` — re-delivered inbound (drop it)
  - `{:ignored, type}` — non-user inbound (not forwarded)
  - `{:error, reason}` — parse failure
  """
  @spec route_ingress(
          String.t(),
          BoundedUUIDSet.t(),
          BoundedUUIDSet.t()
        ) ::
          {:inbound_message, message(), BoundedUUIDSet.t()}
          | {:control_request, control_request()}
          | {:control_response, control_response()}
          | {:echo, String.t()}
          | {:duplicate_inbound, String.t()}
          | {:ignored, String.t()}
          | {:error, term()}
  def route_ingress(raw_json, posted_uuids, inbound_uuids)
      when is_binary(raw_json) do
    with {:ok, parsed} <- Jason.decode(raw_json),
         true <- is_map(parsed) and Map.has_key?(parsed, "type") do
      uuid = if is_binary(parsed["uuid"]), do: parsed["uuid"], else: nil
      type = parsed["type"]

      cond do
        type == "control_response" ->
          {:control_response, parsed}

        type == "control_request" ->
          {:control_request, parsed}

        not is_map(parsed) or not is_binary(type) ->
          {:ignored, "non_sdk_message"}

        # Check for echo of our own outbound message
        uuid != nil and BoundedUUIDSet.member?(posted_uuids, uuid) ->
          Logger.debug("[bridge:messaging] Ignoring echo: type=#{type} uuid=#{uuid}")
          {:echo, uuid}

        # Check for re-delivery of already-forwarded inbound
        uuid != nil and BoundedUUIDSet.member?(inbound_uuids, uuid) ->
          Logger.debug(
            "[bridge:messaging] Ignoring re-delivered inbound: type=#{type} uuid=#{uuid}"
          )

          {:duplicate_inbound, uuid}

        type == "user" ->
          new_inbound = if uuid, do: BoundedUUIDSet.add(inbound_uuids, uuid), else: inbound_uuids
          Logger.debug("[bridge:messaging] Inbound user message uuid=#{uuid || "none"}")
          {:inbound_message, parsed, new_inbound}

        true ->
          Logger.debug("[bridge:messaging] Ignoring non-user inbound type=#{type}")
          {:ignored, type}
      end
    else
      {:error, reason} -> {:error, {:json_parse_error, reason}}
      false -> {:error, :missing_type_field}
    end
  end

  @doc """
  Build a `control_response` reply for a server-initiated `control_request`.

  Handles the subtypes defined in the bridge protocol:
  - `initialize` → respond with minimal capabilities (commands=[], models=[])
  - `set_model` → acknowledge and return `{:set_model, model}`
  - `set_max_thinking_tokens` → acknowledge and return `{:set_max_thinking_tokens, n}`
  - `set_permission_mode` → call `permission_mode_handler` and respond ok/error
  - `interrupt` → acknowledge and return `:interrupt`
  - anything else → respond with error (so server doesn't hang waiting)

  Returns `{reply_map, action}` where `action` describes the side-effect the
  caller should apply to the session, or `:noop`.
  """
  @spec build_control_response(
          control_request(),
          String.t(),
          keyword()
        ) :: {control_response(), term()}
  def build_control_response(request, session_id, opts \\ []) do
    request_id = request["request_id"]
    inner = request["request"] || %{}
    subtype = inner["subtype"]
    outbound_only = Keyword.get(opts, :outbound_only, false)
    permission_mode_handler = Keyword.get(opts, :permission_mode_handler)

    # For outbound-only mode, reject everything except initialize
    if outbound_only and subtype != "initialize" do
      response = error_response(request_id, "This session is outbound-only.")

      {%{"type" => "control_response", "response" => response, "session_id" => session_id},
       :noop}
    else
      {response_payload, action} = handle_subtype(subtype, request_id, inner, permission_mode_handler)

      response = %{
        "type" => "control_response",
        "response" => response_payload,
        "session_id" => session_id
      }

      {response, action}
    end
  end

  @doc """
  Build a minimal `result` (type=result, subtype=success) message for session
  archival. The server requires this before a WebSocket close to trigger
  server-side archival of the session.
  """
  @spec make_result_message(String.t()) :: map()
  def make_result_message(session_id) do
    %{
      "type" => "result",
      "subtype" => "success",
      "duration_ms" => 0,
      "duration_api_ms" => 0,
      "is_error" => false,
      "num_turns" => 0,
      "result" => "",
      "stop_reason" => nil,
      "total_cost_usd" => 0,
      "usage" => empty_usage(),
      "modelUsage" => %{},
      "permission_denials" => [],
      "session_id" => session_id,
      "uuid" => generate_uuid()
    }
  end

  @doc "Create a fresh pair of UUID ring buffers."
  @spec new_uuid_sets() :: {BoundedUUIDSet.t(), BoundedUUIDSet.t()}
  def new_uuid_sets do
    {BoundedUUIDSet.new(@ring_capacity), BoundedUUIDSet.new(@ring_capacity)}
  end

  @doc "Record an outbound UUID so its echo can be detected."
  @spec record_posted_uuid(BoundedUUIDSet.t(), String.t() | nil) :: BoundedUUIDSet.t()
  def record_posted_uuid(set, nil), do: set
  def record_posted_uuid(set, uuid), do: BoundedUUIDSet.add(set, uuid)

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp handle_subtype("initialize", request_id, _inner, _handler) do
    payload = %{
      "subtype" => "success",
      "request_id" => request_id,
      "response" => %{
        "commands" => [],
        "output_style" => "normal",
        "available_output_styles" => ["normal"],
        "models" => [],
        "account" => %{},
        "pid" => System.pid() |> then(&"#{&1}")
      }
    }

    {payload, :noop}
  end

  defp handle_subtype("set_model", request_id, inner, _handler) do
    model = inner["model"]
    payload = success_response(request_id)
    {payload, {:set_model, model}}
  end

  defp handle_subtype("set_max_thinking_tokens", request_id, inner, _handler) do
    tokens = inner["max_thinking_tokens"]
    payload = success_response(request_id)
    {payload, {:set_max_thinking_tokens, tokens}}
  end

  defp handle_subtype("set_permission_mode", request_id, inner, handler) do
    mode = inner["mode"]

    result =
      if is_function(handler, 1) do
        handler.(mode)
      else
        {:error, "set_permission_mode is not supported in this context"}
      end

    case result do
      :ok ->
        {success_response(request_id), {:set_permission_mode, mode}}

      {:ok} ->
        {success_response(request_id), {:set_permission_mode, mode}}

      {:error, msg} when is_binary(msg) ->
        {error_response(request_id, msg), :noop}
    end
  end

  defp handle_subtype("interrupt", request_id, _inner, _handler) do
    {success_response(request_id), :interrupt}
  end

  defp handle_subtype(unknown, request_id, _inner, _handler) do
    msg = "REPL bridge does not handle control_request subtype: #{unknown}"
    {error_response(request_id, msg), :noop}
  end

  defp success_response(request_id) do
    %{"subtype" => "success", "request_id" => request_id}
  end

  defp error_response(request_id, message) do
    %{"subtype" => "error", "request_id" => request_id, "error" => message}
  end

  defp empty_usage do
    %{
      "input_tokens" => 0,
      "output_tokens" => 0,
      "cache_creation_input_tokens" => 0,
      "cache_read_input_tokens" => 0
    }
  end

  defp generate_uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    :io_lib.format(
      "~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
      [a, b, band(c, 0x0FFF), bor(band(d, 0x3FFF), 0x8000), e]
    )
    |> IO.iodata_to_binary()
  end
end
