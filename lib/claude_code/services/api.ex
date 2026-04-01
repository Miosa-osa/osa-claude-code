defmodule ClaudeCode.Services.API do
  @moduledoc """
  Top-level facade for the Anthropic API services.

  This module is aliased as `ClaudeCode.Services.API` throughout the query
  pipeline.  It delegates to the sub-modules that own the actual logic:

    * `ClaudeCode.Services.API.Router`    — provider selection and routing
    * `ClaudeCode.Services.API.Client`    — direct Anthropic HTTP client
    * `ClaudeCode.Services.API.Streaming` — SSE stream parser

  ## Streaming entry point

  The query loop (`ClaudeCode.Query.Query`) calls `stream/2` with a request map
  and an `Auth.t()`.  This function converts the request into a lazy
  `Stream.resource`-backed enumerable of parsed SSE event tuples so the loop
  can iterate over them with `Enum.reduce_while/3`.

  Each element in the stream is a map matching the shape that the query loop
  handles in `handle_stream_event/2`:

      %{type: "message_start" | "content_block_start" | "content_block_delta" |
              "content_block_stop" | "message_delta" | "message_stop",
        message: map() | nil}     # present on "message_stop"

  ## Non-streaming usage

  `create_message/2` delegates to `Router.create_message/3` for callers that
  need a complete (non-streaming) response.
  """

  alias ClaudeCode.Services.API.Auth
  alias ClaudeCode.Services.API.Client
  alias ClaudeCode.Services.API.Router
  alias ClaudeCode.Services.API.Streaming
  alias ClaudeCode.Types

  require Logger

  # ── Stream API ─────────────────────────────────────────────────────────────

  @doc """
  Stream a message from the API and return a lazy enumerable of SSE events.

  `request` is a map with the following keys (atom or string):

    * `:model`      — model string
    * `:max_tokens` — maximum output tokens
    * `:messages`   — list of conversation turns
    * `:system`     — system prompt (string or list of content blocks)
    * `:tools`      — list of tool definitions
    * `:stream`     — should always be `true` (set by caller)

  `auth` is an `Auth.t()` struct.

  Returns `{:ok, stream}` where `stream` is an `Enumerable` of event maps, or
  `{:error, reason}` on connection/auth failure.

  Each event map has at minimum a `type` key (string) matching the Anthropic
  SSE event names.  The `message_stop` event additionally carries a `:message`
  key containing the assembled assistant message.
  """
  @spec stream(map(), Auth.t()) :: {:ok, Enumerable.t()} | {:error, term()}
  def stream(request, auth) do
    parent = self()
    ref = make_ref()
    stream_state = Streaming.new()

    opts = auth_to_opts(auth)

    callback = fn
      {:stream_event, type, data} ->
        send(parent, {ref, :event, type, data})

      {:done, _response} ->
        send(parent, {ref, :done})

      {:error, reason} ->
        send(parent, {ref, :error, reason})

      _ ->
        :ok
    end

    task =
      Task.async(fn ->
        Client.stream_message(request, callback, opts)
      end)

    stream =
      Stream.resource(
        fn -> %{ref: ref, task: task, state: stream_state, done: false} end,
        fn acc ->
          if acc.done do
            {:halt, acc}
          else
            receive_next(acc)
          end
        end,
        fn acc ->
          case Task.yield(acc.task, 0) do
            nil -> Task.shutdown(acc.task, :brutal_kill)
            _ -> :ok
          end
        end
      )

    {:ok, stream}
  end

  # ── Non-streaming API ──────────────────────────────────────────────────────

  @doc """
  Send a complete (non-streaming) message.

  Delegates to `Router.create_message/3` for multi-provider support.
  `auth` is merged into opts so the selected provider can use it.
  """
  @spec create_message(map(), Auth.t()) ::
          {:ok, Types.api_response()} | {:error, term()}
  def create_message(request, auth) do
    messages = Map.get(request, :messages, Map.get(request, "messages", []))
    tools = Map.get(request, :tools, Map.get(request, "tools", []))
    opts = request_to_opts(request) ++ auth_to_opts(auth)

    Router.create_message(messages, tools, opts)
  end

  # ── Capability queries ─────────────────────────────────────────────────────

  @doc "Returns the active provider name atom."
  @spec active_provider_name(keyword()) :: String.t()
  defdelegate active_provider_name(opts \\ []), to: Router

  @doc "Returns `true` if the active provider supports extended thinking."
  @spec supports_thinking?(keyword()) :: boolean()
  defdelegate supports_thinking?(opts \\ []), to: Router

  @doc "Returns `true` if the active provider supports tool use."
  @spec supports_tools?(keyword()) :: boolean()
  defdelegate supports_tools?(opts \\ []), to: Router

  # ── Private ────────────────────────────────────────────────────────────────

  # Convert Auth.t() to keyword opts accepted by Client / Router.
  defp auth_to_opts(%{type: :api_key, value: key}), do: [api_key: key]
  defp auth_to_opts(%{type: :oauth_token, value: token}), do: [oauth_token: token]
  defp auth_to_opts(%{type: :bearer, value: token}), do: [oauth_token: token]
  defp auth_to_opts(_), do: []

  # Pull scalar fields from a request map into keyword opts for the Router.
  defp request_to_opts(request) do
    request
    |> Map.take([:model, :max_tokens, :system, :tool_choice, :thinking, :temperature])
    |> Enum.map(fn {k, v} -> {k, v} end)
  end

  # Pull the next batch of events from the mailbox for the stream enumerable.
  defp receive_next(acc) do
    ref = acc.ref

    receive do
      {^ref, :event, type, data} ->
        event = Map.merge(data, %{"type" => type, type: type})
        new_state = apply_to_state(acc.state, type, data)
        acc = %{acc | state: new_state}

        # If this is message_stop, enrich the event with the assembled message.
        final_event =
          if type == "message_stop" do
            case Streaming.finalize(acc.state) do
              {:ok, message} -> Map.put(event, :message, message)
              _ -> event
            end
          else
            event
          end

        {[final_event], acc}

      {^ref, :done} ->
        {:halt, %{acc | done: true}}

      {^ref, :error, reason} ->
        Logger.error("[Services.API] Streaming error: #{inspect(reason)}")
        {:halt, %{acc | done: true}}
    after
      600_000 ->
        Logger.error("[Services.API] Stream receive timeout after 10 minutes")
        {:halt, %{acc | done: true}}
    end
  end

  defp apply_to_state(state, type, data) do
    case Streaming.apply_event(state, type, data) do
      {:ok, updated, _block} -> updated
      {:error, _} -> state
    end
  end
end
