defmodule ClaudeCode.Services.API.Client do
  @moduledoc """
  Main API client for the Anthropic Claude messages API.

  This module implements the low-level HTTP layer for direct Anthropic API calls
  and is also used internally by `ClaudeCode.Services.API.Providers.Anthropic`.

  For multi-provider usage (OpenAI, Bedrock, Vertex, OpenRouter, Ollama) use
  `ClaudeCode.Services.API.Router` or the provider modules directly. The Router
  auto-detects the active provider from environment variables so most callers
  should migrate to it:

      # Before (Anthropic-only):
      Client.create_message(request, opts)

      # After (any provider, auto-detected):
      Router.create_message(messages, tools, opts)

  Provides:
  - `create_message/2` — send a complete (non-streaming) request
  - `stream_message/3` — stream response chunks via callback or to a process
  - Retry logic with exponential backoff and jitter
  - Rate-limit (429) and overload (529) handling
  - Token usage accumulation from SSE events
  - Support for tools, system prompts, and extended thinking

  ## Configuration

  Options accepted by both `create_message/2` and `stream_message/3`:

    * `:api_key` — explicit API key (falls back to `ANTHROPIC_API_KEY` env)
    * `:oauth_token` — explicit OAuth token (falls back to `ANTHROPIC_AUTH_TOKEN` env)
    * `:model` — model ID string (default: claude-sonnet-4-5)
    * `:max_tokens` — maximum output tokens (default: model limit)
    * `:system` — system prompt string or list of content block maps
    * `:tools` — list of tool definition maps
    * `:tool_choice` — map like `%{type: "auto"}` or `%{type: "tool", name: "..."}`
    * `:thinking` — thinking config map, e.g. `%{type: "enabled", budget_tokens: 10_000}`
                    or `%{type: "adaptive"}` for adaptive mode
    * `:temperature` — float; omitted when thinking is enabled (API requirement)
    * `:betas` — list of beta feature strings to request
    * `:base_url` — override API base URL (default: https://api.anthropic.com)
    * `:timeout_ms` — HTTP request timeout in milliseconds (default: 600_000)
    * `:max_retries` — maximum retry attempts (default: 10)
    * `:metadata` — map merged into `metadata` request field

  ## Retry behaviour

  Retries on:
  - 429 (rate limit) — honours `retry-after` header
  - 408, 409, 500+ (transient server errors)
  - 529 (overloaded) — up to 3 consecutive before error

  Does NOT retry on:
  - 400 (bad request)
  - 401, 403 (auth errors — caller should refresh token)
  - 404

  Delay formula: `min(500ms * 2^(attempt-1), 32_000ms) + uniform jitter up to 25%`

  Ported from: src/services/api/client.ts, src/services/api/claude.ts,
               src/services/api/withRetry.ts
  """

  require Logger

  alias ClaudeCode.Services.API.Auth
  alias ClaudeCode.Services.API.Models
  alias ClaudeCode.Services.API.Streaming
  alias ClaudeCode.Types

  # ── Constants ──────────────────────────────────────────────────────────

  @default_base_url "https://api.anthropic.com"
  @messages_path "/v1/messages"
  @default_timeout_ms 600_000
  @default_max_retries 10
  # Base delay for exponential backoff
  @base_delay_ms 500
  @max_delay_ms 32_000
  # Max consecutive 529 errors before giving up
  @max_529_retries 3
  @user_agent "ClaudeCode-Elixir/0.1.0"

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Send a complete (non-streaming) message to the Claude API.

  Returns `{:ok, response}` or `{:error, reason}`.

  ## Example

      request = %{
        messages: [%{role: "user", content: "Hello!"}],
        model: "claude-sonnet-4-5",
        max_tokens: 1024
      }
      {:ok, response} = ClaudeCode.Services.API.Client.create_message(request, [])
      IO.inspect(response.content)
  """
  @spec create_message(map(), keyword()) ::
          {:ok, Types.api_response()} | {:error, api_error()}
  def create_message(request, opts \\ []) do
    auth = build_auth(opts)
    config = build_config(opts)
    params = build_params(request, config)

    with_retry(auth, config, params, fn req_opts ->
      do_request(auth, config, params, req_opts)
    end)
  end

  @doc """
  Stream a message response from the Claude API.

  The `callback` function is called for each completed content block and
  for final usage/stop_reason events. It receives one of:

    * `{:content_block, block}` — a completed content block map
    * `{:stream_event, type, data}` — raw SSE event (for callers that need
      fine-grained visibility, e.g. live token streaming)
    * `{:done, response}` — final assembled response on success
    * `{:error, reason}` — terminal error

  Returns `{:ok, final_response}` once streaming is complete, or
  `{:error, reason}` on failure. The callback is always called with
  `{:done, response}` or `{:error, reason}` before this function returns.

  ## Example

      request = %{
        messages: [%{role: "user", content: "Write a haiku."}],
        model: "claude-sonnet-4-5",
        max_tokens: 256
      }

      callback = fn
        {:content_block, %{type: :text, text: text}} -> IO.write(text)
        {:done, _response} -> IO.puts("")
        _ -> :ok
      end

      {:ok, response} = ClaudeCode.Services.API.Client.stream_message(request, callback)
  """
  @spec stream_message(map(), (term() -> any()), keyword()) ::
          {:ok, Types.api_response()} | {:error, api_error()}
  def stream_message(request, callback, opts \\ []) when is_function(callback, 1) do
    auth = build_auth(opts)
    config = build_config(opts)
    params = build_params(request, config) |> Map.put(:stream, true)

    with_retry(auth, config, params, fn req_opts ->
      do_stream_request(auth, config, params, callback, req_opts)
    end)
  end

  @doc """
  Verify that an API key or OAuth token is valid by making a minimal test
  request. Returns `{:ok, true}` on success, `{:ok, false}` on auth error,
  or `{:error, reason}` on network/unexpected errors.
  """
  @spec verify_credentials(keyword()) :: {:ok, boolean()} | {:error, term()}
  def verify_credentials(opts \\ []) do
    request = %{
      messages: [%{role: "user", content: "test"}],
      model: Models.small_fast_model(),
      max_tokens: 1
    }

    case create_message(request, Keyword.merge(opts, max_retries: 2)) do
      {:ok, _} -> {:ok, true}
      {:error, %{status: 401}} -> {:ok, false}
      {:error, %{status: 403}} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Thin shim: delegates to `ClaudeCode.Services.API.Router.create_message/3`.

  Use this when you want the multi-provider abstraction layer to select the
  correct backend automatically from environment variables, while still calling
  through the familiar `Client` module name.

  `messages` and `tools` are lists in canonical Anthropic format; all other
  options (model, max_tokens, system, thinking, etc.) are forwarded to the
  selected provider.
  """
  @spec create_message_via_router([map()], [map()], keyword()) ::
          {:ok, Types.api_response()} | {:error, term()}
  def create_message_via_router(messages, tools \\ [], opts \\ []) do
    ClaudeCode.Services.API.Router.create_message(messages, tools, opts)
  end

  @doc """
  Thin shim: delegates to `ClaudeCode.Services.API.Router.stream_message/3`.

  The `:callback` opt is required (1-arity function).
  """
  @spec stream_message_via_router([map()], [map()], keyword()) ::
          {:ok, Types.api_response()} | {:error, term()}
  def stream_message_via_router(messages, tools \\ [], opts \\ []) do
    ClaudeCode.Services.API.Router.stream_message(messages, tools, opts)
  end

  # ── Error type ─────────────────────────────────────────────────────────

  @typedoc """
  API error returned by client functions.

  Fields:
  - `:status` — HTTP status code (integer) or `:network` for connection errors
  - `:type` — error type string from the API (e.g. "authentication_error")
  - `:message` — human-readable error message
  - `:headers` — response headers map (present on HTTP errors)
  """
  @type api_error :: %{
          status: pos_integer() | :network | :timeout | :parse_error,
          type: String.t() | nil,
          message: String.t(),
          headers: map()
        }

  # ── Private: request building ──────────────────────────────────────────

  defp build_auth(opts) do
    cond do
      token = Keyword.get(opts, :oauth_token) ->
        Auth.from_oauth_token(token)

      key = Keyword.get(opts, :api_key) ->
        Auth.from_api_key(key)

      true ->
        Auth.from_env()
    end
  end

  defp build_config(opts) do
    %{
      base_url: Keyword.get(opts, :base_url, base_url_from_env()),
      timeout_ms: Keyword.get(opts, :timeout_ms, timeout_from_env()),
      max_retries: Keyword.get(opts, :max_retries, max_retries_from_env())
    }
  end

  defp build_params(request, config) do
    model = Map.get(request, :model, Map.get(request, "model", Models.default_sonnet()))

    max_tokens =
      Map.get(request, :max_tokens) ||
        Map.get(request, "max_tokens") ||
        Models.max_output_tokens(model)

    params = %{
      model: model,
      max_tokens: max_tokens,
      messages: normalize_messages(Map.get(request, :messages, Map.get(request, "messages", [])))
    }

    # config fields are not part of the API payload — suppress unused warning
    _ = config

    params
    |> maybe_put(:system, request)
    |> maybe_put(:tools, request)
    |> maybe_put(:tool_choice, request)
    |> maybe_put(:thinking, request)
    |> maybe_put(:betas, request)
    |> maybe_put(:metadata, request)
    |> maybe_put_temperature(request)
  end

  defp maybe_put(params, key, request) do
    value = Map.get(request, key) || Map.get(request, to_string(key))

    if value != nil and value != [] do
      Map.put(params, key, value)
    else
      params
    end
  end

  defp maybe_put_temperature(params, request) do
    # The API requires temperature: 1 when thinking is enabled; omit it entirely
    # to let the API use its default. Only include temperature when thinking is
    # disabled and the caller explicitly requested it.
    has_thinking =
      case Map.get(request, :thinking) || Map.get(request, "thinking") do
        %{type: type} when type in ["enabled", "adaptive"] -> true
        %{"type" => type} when type in ["enabled", "adaptive"] -> true
        _ -> false
      end

    if has_thinking do
      params
    else
      case Map.get(request, :temperature) || Map.get(request, "temperature") do
        nil -> params
        temp -> Map.put(params, :temperature, temp)
      end
    end
  end

  # Ensure all message content is in the expected map format with atom keys
  defp normalize_messages(messages) when is_list(messages) do
    Enum.map(messages, &normalize_message/1)
  end

  defp normalize_message(%{role: _, content: _} = msg), do: msg

  defp normalize_message(%{"role" => role, "content" => content}) do
    %{role: role, content: content}
  end

  defp normalize_message(msg), do: msg

  # ── Private: HTTP execution ─────────────────────────────────────────────

  defp do_request(auth, config, params, req_opts) do
    url = config.base_url <> @messages_path
    headers = build_headers(auth, params)
    body = build_body(params)

    Logger.debug("[API] POST #{url} model=#{params.model}")

    case Req.post(url,
           headers: headers,
           json: body,
           receive_timeout: Keyword.get(req_opts, :timeout_ms, config.timeout_ms),
           retry: false
         ) do
      {:ok, %Req.Response{status: status, body: body, headers: resp_headers}}
      when status in 200..299 ->
        parse_response(body, resp_headers)

      {:ok, %Req.Response{status: status, body: body, headers: resp_headers}} ->
        {:error, build_http_error(status, body, resp_headers)}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, %{status: :timeout, type: "timeout", message: "Request timed out", headers: %{}}}

      {:error, %Req.TransportError{reason: reason}} ->
        {:error,
         %{
           status: :network,
           type: "connection_error",
           message: "Network error: #{inspect(reason)}",
           headers: %{}
         }}

      {:error, reason} ->
        {:error,
         %{
           status: :network,
           type: "unknown",
           message: "Unexpected error: #{inspect(reason)}",
           headers: %{}
         }}
    end
  end

  defp do_stream_request(auth, config, params, callback, req_opts) do
    url = config.base_url <> @messages_path
    headers = build_headers(auth, params)
    body = build_body(params)
    stream_state = Streaming.new()
    start_ms = System.monotonic_time(:millisecond)

    Logger.debug("[API] POST #{url} (streaming) model=#{params.model}")

    parent = self()
    ref = make_ref()

    # Spawn an async task to consume the Req stream
    task =
      Task.async(fn ->
        result =
          Req.post(url,
            headers: headers,
            json: body,
            receive_timeout: Keyword.get(req_opts, :timeout_ms, config.timeout_ms),
            retry: false,
            into: fn {:data, chunk}, {req, resp} ->
              send(parent, {ref, :chunk, chunk})
              {:cont, {req, resp}}
            end
          )

        send(parent, {ref, :done, result})
      end)

    final_result = consume_stream(ref, stream_state, callback, start_ms)

    # Wait for the streaming task to finish; bound by the configured timeout so
    # a stalled Req stream cannot block the caller forever.
    task_timeout = Keyword.get(req_opts, :timeout_ms, config.timeout_ms)

    case Task.yield(task, task_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} -> :ok
      nil -> Logger.warning("[API] Streaming task did not finish within timeout; killed")
      {:exit, reason} -> Logger.warning("[API] Streaming task exited: #{inspect(reason)}")
    end

    final_result
  end

  defp consume_stream(ref, state, callback, start_ms) do
    receive do
      {^ref, :chunk, chunk} ->
        events = Streaming.parse_chunk(chunk)

        {new_state, result} =
          Enum.reduce_while(events, {state, :continue}, fn {type, data}, {s, _} ->
            now_ms = System.monotonic_time(:millisecond)
            ttft = if s.ttft_ms == nil, do: now_ms - start_ms, else: s.ttft_ms
            s = if s.ttft_ms == nil, do: %{s | ttft_ms: ttft}, else: s

            callback.({:stream_event, type, data})

            case Streaming.apply_event(s, type, data) do
              {:ok, updated, nil} ->
                {:cont, {updated, :continue}}

              {:ok, updated, completed_block} ->
                callback.({:content_block, completed_block})
                {:cont, {updated, :continue}}

              {:error, reason} ->
                {:halt, {s, {:error, reason}}}
            end
          end)

        case result do
          {:error, reason} ->
            callback.({:error, reason})
            {:error, %{status: :parse_error, type: "parse_error", message: inspect(reason), headers: %{}}}

          :continue ->
            consume_stream(ref, new_state, callback, start_ms)
        end

      {^ref, :done, {:ok, %Req.Response{status: status, headers: resp_headers}}}
      when status in 200..299 ->
        case Streaming.finalize(state) do
          {:ok, response} ->
            callback.({:done, response})
            {:ok, response}

          {:error, :incomplete} ->
            err = %{
              status: :parse_error,
              type: "incomplete_stream",
              message: "Stream ended without completing the message",
              headers: resp_headers_to_map(resp_headers)
            }

            callback.({:error, err})
            {:error, err}
        end

      {^ref, :done, {:ok, %Req.Response{status: status, body: body, headers: resp_headers}}} ->
        err = build_http_error(status, body, resp_headers)
        callback.({:error, err})
        {:error, err}

      {^ref, :done, {:error, %Req.TransportError{reason: :timeout}}} ->
        err = %{status: :timeout, type: "timeout", message: "Request timed out", headers: %{}}
        callback.({:error, err})
        {:error, err}

      {^ref, :done, {:error, %Req.TransportError{reason: reason}}} ->
        err = %{
          status: :network,
          type: "connection_error",
          message: "Network error: #{inspect(reason)}",
          headers: %{}
        }

        callback.({:error, err})
        {:error, err}

      {^ref, :done, {:error, reason}} ->
        err = %{
          status: :network,
          type: "unknown",
          message: "Unexpected error: #{inspect(reason)}",
          headers: %{}
        }

        callback.({:error, err})
        {:error, err}
    end
  end

  # ── Private: retry logic ───────────────────────────────────────────────

  defp with_retry(auth, config, params, operation) do
    max_retries = config.max_retries
    do_retry(auth, config, params, operation, 1, max_retries, 0, nil)
  end

  defp do_retry(_auth, _config, _params, _operation, attempt, max_retries, _consecutive_529, last_error)
       when attempt > max_retries + 1 do
    {:error,
     last_error ||
       %{status: :network, type: "max_retries", message: "Exceeded max retries", headers: %{}}}
  end

  defp do_retry(auth, config, params, operation, attempt, max_retries, consecutive_529, _last_error) do
    req_opts = [timeout_ms: config.timeout_ms]

    case operation.(req_opts) do
      {:ok, _} = success ->
        success

      {:error, %{status: status} = error} when status in [408, 409] ->
        delay = retry_delay(attempt, nil)
        Logger.debug("[API] Retrying after #{status} (attempt #{attempt}), delay=#{delay}ms")
        Process.sleep(delay)
        do_retry(auth, config, params, operation, attempt + 1, max_retries, consecutive_529, error)

      {:error, %{status: 429, headers: headers} = error} ->
        if attempt > max_retries do
          {:error, error}
        else
          retry_after = get_retry_after(headers)
          delay = retry_delay(attempt, retry_after)
          Logger.debug("[API] Rate limited (429), retrying in #{delay}ms (attempt #{attempt})")
          Process.sleep(delay)

          do_retry(
            auth,
            config,
            params,
            operation,
            attempt + 1,
            max_retries,
            consecutive_529,
            error
          )
        end

      {:error, %{status: 529, headers: headers} = error} ->
        new_consecutive = consecutive_529 + 1

        if new_consecutive >= @max_529_retries or attempt > max_retries do
          Logger.warning("[API] Too many 529 overload errors, giving up after #{new_consecutive} attempts")
          {:error, error}
        else
          retry_after = get_retry_after(headers)
          delay = retry_delay(attempt, retry_after)
          Logger.debug("[API] Overloaded (529), retrying in #{delay}ms (attempt #{attempt})")
          Process.sleep(delay)

          do_retry(
            auth,
            config,
            params,
            operation,
            attempt + 1,
            max_retries,
            new_consecutive,
            error
          )
        end

      {:error, %{status: status} = error} when is_integer(status) and status >= 500 ->
        if attempt > max_retries do
          {:error, error}
        else
          delay = retry_delay(attempt, nil)
          Logger.debug("[API] Server error #{status}, retrying in #{delay}ms (attempt #{attempt})")
          Process.sleep(delay)
          do_retry(auth, config, params, operation, attempt + 1, max_retries, consecutive_529, error)
        end

      {:error, %{status: :network} = error} ->
        if attempt > max_retries do
          {:error, error}
        else
          delay = retry_delay(attempt, nil)
          Logger.debug("[API] Network error, retrying in #{delay}ms (attempt #{attempt})")
          Process.sleep(delay)
          do_retry(auth, config, params, operation, attempt + 1, max_retries, consecutive_529, error)
        end

      {:error, _} = terminal_error ->
        # 400, 401, 403, 404 and other non-retryable errors
        terminal_error
    end
  end

  @spec retry_delay(pos_integer(), String.t() | non_neg_integer() | nil) :: non_neg_integer()
  defp retry_delay(_attempt, retry_after_seconds) when is_integer(retry_after_seconds) do
    retry_after_seconds * 1_000
  end

  defp retry_delay(_attempt, retry_after_str) when is_binary(retry_after_str) do
    case Integer.parse(retry_after_str) do
      {seconds, ""} -> seconds * 1_000
      _ -> @base_delay_ms
    end
  end

  defp retry_delay(attempt, nil) do
    base = min(@base_delay_ms * Integer.pow(2, attempt - 1), @max_delay_ms)
    jitter = trunc(:rand.uniform() * 0.25 * base)
    base + jitter
  end

  defp get_retry_after(headers) when is_map(headers) do
    Map.get(headers, "retry-after") || Map.get(headers, "Retry-After")
  end

  defp get_retry_after(_), do: nil

  # ── Private: request/response helpers ─────────────────────────────────

  defp build_headers(auth, params) do
    base = Auth.to_headers(auth)

    content_type = [{"content-type", "application/json"}, {"user-agent", @user_agent}]

    beta_headers =
      case Map.get(params, :betas) do
        nil -> []
        [] -> []
        betas -> [{"anthropic-beta", Enum.join(betas, ",")}]
      end

    base ++ content_type ++ beta_headers
  end

  defp build_body(params) do
    # Strip fields that are not part of the API payload
    params
    |> Map.drop([:betas])
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      Map.put(acc, to_string(k), v)
    end)
    |> encode_thinking()
    |> encode_tool_choice()
    |> encode_system()
  end

  # Thinking must be sent as a map with snake_case string keys
  defp encode_thinking(%{"thinking" => %{type: type} = thinking} = body) do
    encoded =
      case type do
        :enabled ->
          %{"type" => "enabled", "budget_tokens" => Map.get(thinking, :budget_tokens, 10_000)}

        :adaptive ->
          %{"type" => "adaptive"}

        "enabled" ->
          %{
            "type" => "enabled",
            "budget_tokens" => Map.get(thinking, "budget_tokens", 10_000)
          }

        "adaptive" ->
          %{"type" => "adaptive"}

        _ ->
          nil
      end

    if encoded, do: Map.put(body, "thinking", encoded), else: Map.delete(body, "thinking")
  end

  defp encode_thinking(body), do: body

  defp encode_tool_choice(%{"tool_choice" => %{type: type} = tc} = body) do
    encoded =
      case type do
        :auto -> %{"type" => "auto"}
        :any -> %{"type" => "any"}
        :none -> %{"type" => "none"}
        :tool -> %{"type" => "tool", "name" => Map.get(tc, :name, Map.get(tc, "name"))}
        str when is_binary(str) -> %{"type" => str}
        _ -> nil
      end

    if encoded,
      do: Map.put(body, "tool_choice", encoded),
      else: Map.delete(body, "tool_choice")
  end

  defp encode_tool_choice(%{"tool_choice" => %{"type" => _}} = body), do: body
  defp encode_tool_choice(body), do: body

  # System prompt can be a string or a list of content block maps
  defp encode_system(%{"system" => system} = body) when is_binary(system) do
    Map.put(body, "system", system)
  end

  defp encode_system(%{"system" => system} = body) when is_list(system) do
    encoded =
      Enum.map(system, fn
        %{type: :text, text: text} -> %{"type" => "text", "text" => text}
        %{"type" => "text", "text" => text} -> %{"type" => "text", "text" => text}
        block -> block
      end)

    Map.put(body, "system", encoded)
  end

  defp encode_system(body), do: body

  defp parse_response(body, resp_headers) when is_map(body) do
    response = %{
      id: body["id"],
      type: :message,
      role: :assistant,
      content: parse_content_blocks(body["content"] || []),
      model: body["model"],
      stop_reason: parse_stop_reason(body["stop_reason"]),
      usage: parse_usage(body["usage"] || %{})
    }

    {:ok, Map.put(response, :__headers__, resp_headers_to_map(resp_headers))}
  end

  defp parse_response(body, _headers) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> parse_response(decoded, %{})
      {:error, _} -> {:error, %{status: :parse_error, type: "parse_error", message: "Invalid JSON response", headers: %{}}}
    end
  end

  defp parse_content_blocks(blocks) when is_list(blocks) do
    Enum.map(blocks, &parse_content_block/1)
  end

  defp parse_content_block(%{"type" => "text", "text" => text}) do
    %{type: :text, text: text}
  end

  defp parse_content_block(%{"type" => "thinking", "thinking" => thinking} = block) do
    %{type: :thinking, thinking: thinking, signature: Map.get(block, "signature", "")}
  end

  defp parse_content_block(%{"type" => "redacted_thinking", "data" => data}) do
    %{type: :redacted_thinking, data: data}
  end

  defp parse_content_block(%{"type" => "tool_use"} = block) do
    %{
      type: :tool_use,
      id: block["id"],
      name: block["name"],
      input: block["input"] || %{}
    }
  end

  defp parse_content_block(block), do: block

  defp parse_usage(usage_map) do
    %{
      input_tokens: Map.get(usage_map, "input_tokens", 0),
      output_tokens: Map.get(usage_map, "output_tokens", 0),
      cache_creation_input_tokens: Map.get(usage_map, "cache_creation_input_tokens", 0),
      cache_read_input_tokens: Map.get(usage_map, "cache_read_input_tokens", 0)
    }
  end

  defp parse_stop_reason("end_turn"), do: :end_turn
  defp parse_stop_reason("tool_use"), do: :tool_use
  defp parse_stop_reason("max_tokens"), do: :max_tokens
  defp parse_stop_reason("stop_sequence"), do: :stop_sequence
  defp parse_stop_reason("model_context_window_exceeded"), do: :max_tokens
  defp parse_stop_reason(nil), do: nil
  defp parse_stop_reason(other) when is_binary(other) do
    try do
      String.to_existing_atom(other)
    rescue
      ArgumentError -> other
    end
  end

  defp build_http_error(status, body, resp_headers) do
    {type, message} =
      case body do
        %{"error" => %{"type" => t, "message" => m}} ->
          {t, m}

        %{"type" => "error", "error" => %{"type" => t, "message" => m}} ->
          {t, m}

        body when is_binary(body) ->
          case Jason.decode(body) do
            {:ok, %{"error" => %{"type" => t, "message" => m}}} -> {t, m}
            _ -> {"http_error", "HTTP #{status}: #{body}"}
          end

        _ ->
          {"http_error", "HTTP #{status}"}
      end

    %{
      status: status,
      type: type,
      message: message,
      headers: resp_headers_to_map(resp_headers)
    }
  end

  defp resp_headers_to_map(headers) when is_list(headers) do
    Map.new(headers, fn {k, v} -> {k, v} end)
  end

  defp resp_headers_to_map(headers) when is_map(headers), do: headers
  defp resp_headers_to_map(_), do: %{}

  # ── Private: environment helpers ───────────────────────────────────────

  defp base_url_from_env do
    System.get_env("ANTHROPIC_BASE_URL") || @default_base_url
  end

  defp timeout_from_env do
    case System.get_env("API_TIMEOUT_MS") do
      nil -> @default_timeout_ms
      val -> String.to_integer(val)
    end
  end

  defp max_retries_from_env do
    case System.get_env("CLAUDE_CODE_MAX_RETRIES") do
      nil -> @default_max_retries
      val -> String.to_integer(val)
    end
  end
end
