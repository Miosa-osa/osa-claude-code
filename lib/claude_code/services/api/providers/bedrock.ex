defmodule ClaudeCode.Services.API.Providers.Bedrock do
  @moduledoc """
  Provider implementation for AWS Bedrock.

  Routes API calls through the AWS Bedrock runtime, using AWS SigV4 request
  signing and Bedrock's event-stream format for streaming responses.

  ## Authentication

  Standard AWS credential chain is used:
  1. `:aws_access_key_id` / `:aws_secret_access_key` opts
  2. `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY` environment variables
  3. `AWS_SESSION_TOKEN` for temporary credentials (STS / IAM roles)

  ## Configuration opts

    * `:aws_access_key_id` — explicit AWS access key
    * `:aws_secret_access_key` — explicit AWS secret key
    * `:aws_session_token` — STS session token for temporary credentials
    * `:aws_region` — AWS region (falls back to `AWS_REGION`, `AWS_DEFAULT_REGION`, "us-east-1")
    * `:model` — Claude model ID in Anthropic format; auto-mapped to Bedrock ARN
    * `:max_tokens` — maximum output tokens
    * `:system` — system prompt
    * `:tools` — tool definitions in Anthropic format
    * `:tool_choice` — tool choice in Anthropic format
    * `:thinking` — thinking config map
    * `:betas` — beta feature strings
    * `:timeout_ms` — HTTP request timeout (default: 600_000)
    * `:max_retries` — max retry attempts (default: 10)

  ## Model ID mapping

  Anthropic model IDs are mapped to Bedrock model ARNs:

      claude-sonnet-4-5  →  anthropic.claude-sonnet-4-5-v1:0
      claude-opus-4-5    →  anthropic.claude-opus-4-5-v1:0
      claude-haiku-4-5   →  anthropic.claude-haiku-4-5-v1:0

  You can also pass a Bedrock model ARN directly.

  ## Streaming

  Bedrock uses its own binary framing (Amazon EventStream) for streaming
  responses. This implementation converts those frames into Anthropic-format
  SSE events so the shared `Streaming` state machine handles them unchanged.

  Because the Bedrock event stream response body is a raw binary stream (not
  SSE), we perform the following steps in the streaming path:
  1. Receive raw binary chunks from Req.
  2. Frame-decode each chunk (4-byte big-endian length prefix + 4-byte CRC).
  3. Deserialise the JSON payload within each frame.
  4. Emit Anthropic-format `{event_type, data}` tuples.
  """

  use ClaudeCode.Services.API.Provider

  require Logger

  alias ClaudeCode.Services.API.Streaming

  @default_region "us-east-1"
  @bedrock_host_template "bedrock-runtime.{region}.amazonaws.com"
  @base_path "/model/{model}/invoke"
  @stream_path "/model/{model}/invoke-with-response-stream"
  @service "bedrock"
  @default_timeout_ms 600_000
  @default_max_retries 10
  @base_delay_ms 500
  @max_delay_ms 32_000
  @user_agent "ClaudeCode-Elixir/0.1.0"

  # ── Provider callbacks ─────────────────────────────────────────────────

  @impl ClaudeCode.Services.API.Provider
  def name, do: "bedrock"

  @impl ClaudeCode.Services.API.Provider
  def supports_thinking?, do: true

  @impl ClaudeCode.Services.API.Provider
  def supports_tools?, do: true

  @impl ClaudeCode.Services.API.Provider
  def max_tokens(model) do
    cond do
      String.contains?(model, "sonnet") -> 64_000
      String.contains?(model, "opus") -> 32_000
      String.contains?(model, "haiku") -> 16_000
      true -> 8_192
    end
  end

  @impl ClaudeCode.Services.API.Provider
  def create_message(messages, tools, opts) do
    creds = build_creds(opts)
    config = build_config(opts)
    model_id = resolve_model(Keyword.get(opts, :model, "claude-sonnet-4-5"))
    bedrock_model = to_bedrock_model_id(model_id)
    body = build_bedrock_body(messages, tools, opts, model_id, stream: false)
    path = String.replace(@base_path, "{model}", URI.encode(bedrock_model))

    with_retry(config, fn ->
      do_request(creds, config, path, bedrock_model, body)
    end)
  end

  @impl ClaudeCode.Services.API.Provider
  def stream_message(messages, tools, opts) do
    creds = build_creds(opts)
    config = build_config(opts)
    callback = Keyword.fetch!(opts, :callback)
    model_id = resolve_model(Keyword.get(opts, :model, "claude-sonnet-4-5"))
    bedrock_model = to_bedrock_model_id(model_id)
    body = build_bedrock_body(messages, tools, opts, model_id, stream: true)
    path = String.replace(@stream_path, "{model}", URI.encode(bedrock_model))

    with_retry(config, fn ->
      do_stream_request(creds, config, path, bedrock_model, body, callback)
    end)
  end

  # ── HTTP execution ─────────────────────────────────────────────────────

  defp do_request(creds, config, path, _bedrock_model, body) do
    url = build_url(creds.region, path)
    json_body = Jason.encode!(body)
    headers = sign_request(creds, "POST", path, json_body, [{"content-type", "application/json"}])

    Logger.debug("[Bedrock] POST #{url}")

    case Req.post(url,
           headers: headers,
           body: json_body,
           receive_timeout: config.timeout_ms,
           retry: false
         ) do
      {:ok, %Req.Response{status: status, body: resp_body, headers: resp_headers}}
      when status in 200..299 ->
        parse_response(resp_body, resp_headers)

      {:ok, %Req.Response{status: status, body: resp_body, headers: resp_headers}} ->
        {:error, build_http_error(status, resp_body, resp_headers)}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, %{status: :timeout, type: "timeout", message: "Request timed out", headers: %{}}}

      {:error, %Req.TransportError{reason: reason}} ->
        {:error, %{status: :network, type: "connection_error", message: inspect(reason), headers: %{}}}

      {:error, reason} ->
        {:error, %{status: :network, type: "unknown", message: inspect(reason), headers: %{}}}
    end
  end

  defp do_stream_request(creds, config, path, bedrock_model, body, callback) do
    url = build_url(creds.region, path)
    json_body = Jason.encode!(body)

    stream_headers = [
      {"content-type", "application/json"},
      {"accept", "application/vnd.amazon.eventstream"}
    ]

    headers = sign_request(creds, "POST", path, json_body, stream_headers)
    stream_state = Streaming.new()
    start_ms = System.monotonic_time(:millisecond)

    Logger.debug("[Bedrock] POST #{url} (streaming)")

    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        result =
          Req.post(url,
            headers: headers,
            body: json_body,
            receive_timeout: config.timeout_ms,
            retry: false,
            into: fn {:data, chunk}, {req, resp} ->
              send(parent, {ref, :chunk, chunk})
              {:cont, {req, resp}}
            end
          )

        send(parent, {ref, :done, result})
      end)

    # Inject synthetic message_start
    message_id = "msg_bedrock_#{System.os_time(:millisecond)}"

    init_event =
      {"message_start",
       %{
         "message" => %{
           "id" => message_id,
           "type" => "message",
           "role" => "assistant",
           "content" => [],
           "model" => bedrock_model,
           "stop_reason" => nil,
           "stop_sequence" => nil,
           "usage" => %{"input_tokens" => 0, "output_tokens" => 0}
         }
       }}

    {stream_state, _} =
      case Streaming.apply_event(stream_state, "message_start", elem(init_event, 1)) do
        {:ok, updated, _} -> {updated, nil}
        {:error, _} -> {stream_state, nil}
      end

    final_result =
      consume_bedrock_stream(ref, stream_state, callback, start_ms, <<>>)

    case Task.yield(task, config.timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} -> :ok
      nil -> Logger.warning("[Bedrock] Streaming task did not finish within timeout; killed")
      {:exit, reason} -> Logger.warning("[Bedrock] Streaming task exited: #{inspect(reason)}")
    end

    final_result
  end

  # ── Bedrock EventStream frame consumption ─────────────────────────────

  # Bedrock event stream format:
  #   Total byte length (4 bytes, big-endian uint32)
  #   Headers length (4 bytes, big-endian uint32)
  #   Prelude CRC (4 bytes)
  #   Headers (variable)
  #   Payload (variable)
  #   Message CRC (4 bytes)
  #
  # We extract the JSON payload from each frame, ignoring CRC validation for
  # now (transport TLS provides integrity guarantees in practice).

  defp consume_bedrock_stream(ref, state, callback, start_ms, buffer) do
    receive do
      {^ref, :chunk, chunk} ->
        buffer = buffer <> chunk
        {events, buffer} = decode_eventstream_frames(buffer)

        {new_state, result} =
          Enum.reduce_while(events, {state, :continue}, fn {type, data}, {s, _} ->
            now_ms = System.monotonic_time(:millisecond)
            ttft = if s.ttft_ms == nil, do: now_ms - start_ms, else: s.ttft_ms
            s = if s.ttft_ms == nil, do: %{s | ttft_ms: ttft}, else: s

            callback.({:stream_event, type, data})

            case Streaming.apply_event(s, type, data) do
              {:ok, updated, nil} -> {:cont, {updated, :continue}}
              {:ok, updated, block} ->
                callback.({:content_block, block})
                {:cont, {updated, :continue}}
              {:error, reason} -> {:halt, {s, {:error, reason}}}
            end
          end)

        case result do
          {:error, reason} ->
            callback.({:error, reason})
            {:error, %{status: :parse_error, type: "parse_error", message: inspect(reason), headers: %{}}}

          :continue ->
            consume_bedrock_stream(ref, new_state, callback, start_ms, buffer)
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
              message: "Bedrock stream ended without completing the message",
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
        err = %{status: :network, type: "connection_error", message: inspect(reason), headers: %{}}
        callback.({:error, err})
        {:error, err}

      {^ref, :done, {:error, reason}} ->
        err = %{status: :network, type: "unknown", message: inspect(reason), headers: %{}}
        callback.({:error, err})
        {:error, err}
    end
  end

  # Decode as many complete EventStream frames as possible from the buffer.
  # Returns {[{event_type, data_map}], remaining_buffer}.
  defp decode_eventstream_frames(buffer) do
    decode_frames(buffer, [])
  end

  defp decode_frames(buffer, acc) when byte_size(buffer) < 12 do
    {Enum.reverse(acc), buffer}
  end

  defp decode_frames(
         <<total_len::big-unsigned-32, headers_len::big-unsigned-32, _prelude_crc::32,
           rest::binary>> = buffer,
         acc
       ) do
    # total_len includes the 12-byte prelude and the 4-byte trailing message CRC
    payload_len = total_len - 12 - headers_len - 4

    if byte_size(rest) >= headers_len + payload_len + 4 do
      <<_headers::binary-size(headers_len), payload::binary-size(payload_len), _crc::32,
        remaining::binary>> = rest

      events =
        case Jason.decode(payload) do
          {:ok, decoded} -> translate_bedrock_event(decoded)
          {:error, _} -> []
        end

      decode_frames(remaining, Enum.reverse(events) ++ acc)
    else
      # Not enough data yet — return the full buffer intact
      {Enum.reverse(acc), buffer}
    end
  end

  defp decode_frames(_buffer, acc) do
    # Malformed data — discard
    {Enum.reverse(acc), <<>>}
  end

  # Bedrock wraps Anthropic SSE events in its own envelope.
  # The payload is either the raw Anthropic event or a Bedrock-specific wrapper.
  defp translate_bedrock_event(%{"type" => type} = event) do
    [{type, event}]
  end

  defp translate_bedrock_event(%{"chunk" => %{"bytes" => encoded}}) do
    case Base.decode64(encoded) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{"type" => type} = inner} -> [{type, inner}]
          _ -> []
        end

      _ ->
        []
    end
  end

  defp translate_bedrock_event(_), do: []

  # ── Request body ──────────────────────────────────────────────────────

  defp build_bedrock_body(messages, tools, opts, model, extra) do
    stream = Keyword.get(extra, :stream, false)
    max_tokens = Keyword.get(opts, :max_tokens, max_tokens(model))
    system = Keyword.get(opts, :system)
    temperature = Keyword.get(opts, :temperature)
    betas = Keyword.get(opts, :betas, [])

    body = %{
      "anthropic_version" => "bedrock-2023-05-31",
      "messages" => normalise_messages(messages),
      "max_tokens" => max_tokens
    }

    body = if stream, do: Map.put(body, "stream", true), else: body
    body = if system, do: Map.put(body, "system", encode_system(system)), else: body
    body = if temperature, do: Map.put(body, "temperature", temperature), else: body

    body =
      if tools != [] do
        tool_choice = Keyword.get(opts, :tool_choice)
        body = Map.put(body, "tools", encode_tools(tools))
        if tool_choice, do: Map.put(body, "tool_choice", encode_tool_choice(tool_choice)), else: body
      else
        body
      end

    body =
      case Keyword.get(opts, :thinking) do
        nil -> body
        thinking -> Map.put(body, "thinking", encode_thinking(thinking))
      end

    body = if betas != [], do: Map.put(body, "anthropic_beta", Enum.join(betas, ",")), else: body

    body
  end

  defp normalise_messages(messages) do
    Enum.map(messages, fn msg ->
      %{
        "role" => to_string(Map.get(msg, :role) || Map.get(msg, "role")),
        "content" => normalise_content(Map.get(msg, :content) || Map.get(msg, "content"))
      }
    end)
  end

  defp normalise_content(c) when is_binary(c), do: c
  defp normalise_content(blocks) when is_list(blocks), do: Enum.map(blocks, &normalise_block/1)
  defp normalise_content(c), do: c

  defp normalise_block(block) when is_map(block) do
    # Convert atom keys to string keys for the Bedrock payload
    Enum.reduce(block, %{}, fn
      {k, v}, acc when is_atom(k) -> Map.put(acc, to_string(k), normalise_block_value(v))
      {k, v}, acc -> Map.put(acc, k, normalise_block_value(v))
    end)
  end

  defp normalise_block(v), do: v

  defp normalise_block_value(v) when is_atom(v), do: to_string(v)
  defp normalise_block_value(v) when is_map(v), do: normalise_block(v)
  defp normalise_block_value(v) when is_list(v), do: Enum.map(v, &normalise_block_value/1)
  defp normalise_block_value(v), do: v

  defp encode_system(s) when is_binary(s), do: s

  defp encode_system(blocks) when is_list(blocks) do
    Enum.map(blocks, fn b ->
      %{
        "type" => to_string(Map.get(b, :type) || Map.get(b, "type", "text")),
        "text" => Map.get(b, :text) || Map.get(b, "text", "")
      }
    end)
  end

  defp encode_tools(tools) do
    Enum.map(tools, fn t ->
      %{
        "name" => Map.get(t, :name) || Map.get(t, "name", ""),
        "description" => Map.get(t, :description) || Map.get(t, "description", ""),
        "input_schema" =>
          Map.get(t, :input_schema) ||
            Map.get(t, "input_schema", %{"type" => "object", "properties" => %{}})
      }
    end)
  end

  defp encode_tool_choice(%{type: :auto}), do: %{"type" => "auto"}
  defp encode_tool_choice(%{type: :any}), do: %{"type" => "any"}
  defp encode_tool_choice(%{type: :none}), do: %{"type" => "none"}
  defp encode_tool_choice(%{type: :tool, name: n}), do: %{"type" => "tool", "name" => n}
  defp encode_tool_choice(%{"type" => _} = tc), do: tc
  defp encode_tool_choice(_), do: %{"type" => "auto"}

  defp encode_thinking(%{type: :enabled} = t),
    do: %{"type" => "enabled", "budget_tokens" => Map.get(t, :budget_tokens, 10_000)}
  defp encode_thinking(%{type: "enabled"} = t),
    do: %{"type" => "enabled", "budget_tokens" => Map.get(t, "budget_tokens", 10_000)}
  defp encode_thinking(%{type: :adaptive}), do: %{"type" => "adaptive"}
  defp encode_thinking(%{type: "adaptive"}), do: %{"type" => "adaptive"}
  defp encode_thinking(%{"type" => _} = t), do: t
  defp encode_thinking(_), do: %{"type" => "enabled", "budget_tokens" => 10_000}

  # ── Response parsing ──────────────────────────────────────────────────

  defp parse_response(body, resp_headers) when is_map(body) do
    response = %{
      id: Map.get(body, "id", ""),
      type: :message,
      role: :assistant,
      content: parse_content_blocks(Map.get(body, "content", [])),
      model: Map.get(body, "model", ""),
      stop_reason: parse_stop_reason(Map.get(body, "stop_reason")),
      usage: parse_usage(Map.get(body, "usage", %{}))
    }

    {:ok, Map.put(response, :__headers__, resp_headers_to_map(resp_headers))}
  end

  defp parse_response(body, _headers) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> parse_response(decoded, %{})
      {:error, _} -> {:error, %{status: :parse_error, type: "parse_error", message: "Invalid JSON", headers: %{}}}
    end
  end

  defp parse_content_blocks(blocks) do
    Enum.map(blocks, fn
      %{"type" => "text", "text" => t} -> %{type: :text, text: t}
      %{"type" => "thinking", "thinking" => t} = b -> %{type: :thinking, thinking: t, signature: Map.get(b, "signature", "")}
      %{"type" => "redacted_thinking", "data" => d} -> %{type: :redacted_thinking, data: d}
      %{"type" => "tool_use"} = b ->
        %{type: :tool_use, id: b["id"], name: b["name"], input: b["input"] || %{}}
      b -> b
    end)
  end

  defp parse_usage(u) do
    %{
      input_tokens: Map.get(u, "input_tokens", 0),
      output_tokens: Map.get(u, "output_tokens", 0),
      cache_creation_input_tokens: Map.get(u, "cache_creation_input_tokens", 0),
      cache_read_input_tokens: Map.get(u, "cache_read_input_tokens", 0)
    }
  end

  defp parse_stop_reason("end_turn"), do: :end_turn
  defp parse_stop_reason("tool_use"), do: :tool_use
  defp parse_stop_reason("max_tokens"), do: :max_tokens
  defp parse_stop_reason("stop_sequence"), do: :stop_sequence
  defp parse_stop_reason(nil), do: nil
  defp parse_stop_reason(other), do: other

  # ── Model ID mapping ──────────────────────────────────────────────────

  # Maps Anthropic short model names to Bedrock model IDs.
  # Bedrock uses the pattern: anthropic.{model}-v{version}
  @model_map %{
    "claude-opus-4-5" => "anthropic.claude-opus-4-5-v1:0",
    "claude-sonnet-4-5" => "anthropic.claude-sonnet-4-5-v1:0",
    "claude-haiku-4-5" => "anthropic.claude-haiku-4-5-v1:0",
    "claude-3-7-sonnet-20250219" => "anthropic.claude-3-7-sonnet-20250219-v1:0",
    "claude-3-5-sonnet-20241022" => "anthropic.claude-3-5-sonnet-20241022-v2:0",
    "claude-3-5-haiku-20241022" => "anthropic.claude-3-5-haiku-20241022-v1:0",
    "claude-3-opus-20240229" => "anthropic.claude-3-opus-20240229-v1:0"
  }

  defp resolve_model(model), do: model

  defp to_bedrock_model_id(model) do
    cond do
      # Already a Bedrock ARN
      String.starts_with?(model, "anthropic.") -> model
      String.starts_with?(model, "arn:") -> model
      # Known mapping
      mapped = Map.get(@model_map, model) -> mapped
      # Fallback: apply conventional pattern
      true -> "anthropic.#{model}-v1:0"
    end
  end

  # ── AWS SigV4 signing ─────────────────────────────────────────────────

  defp build_url(region, path) do
    host = String.replace(@bedrock_host_template, "{region}", region)
    "https://#{host}#{path}"
  end

  defp sign_request(creds, method, path, body, extra_headers) do
    region = creds.region
    host = String.replace(@bedrock_host_template, "{region}", region)
    now = DateTime.utc_now()
    date_stamp = Calendar.strftime(now, "%Y%m%d")
    datetime_stamp = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")

    # Canonical headers (sorted)
    headers_to_sign =
      [{"host", host}, {"x-amz-date", datetime_stamp}] ++
        (if creds.session_token do
           [{"x-amz-security-token", creds.session_token}]
         else
           []
         end)

    header_names =
      headers_to_sign
      |> Enum.map(fn {k, _} -> k end)
      |> Enum.sort()

    signed_headers = Enum.join(header_names, ";")

    canonical_headers =
      headers_to_sign
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Enum.map(fn {k, v} -> "#{k}:#{String.trim(v)}" end)
      |> Enum.join("\n")

    payload_hash = hash_hex(body)

    canonical_request =
      Enum.join(
        [
          method,
          path,
          "",
          canonical_headers <> "\n",
          signed_headers,
          payload_hash
        ],
        "\n"
      )

    algorithm = "AWS4-HMAC-SHA256"
    credential_scope = "#{date_stamp}/#{region}/#{@service}/aws4_request"
    string_to_sign = "#{algorithm}\n#{datetime_stamp}\n#{credential_scope}\n#{hash_hex(canonical_request)}"

    signing_key =
      ("AWS4" <> creds.secret_key)
      |> hmac_sha256(date_stamp)
      |> hmac_sha256(region)
      |> hmac_sha256(@service)
      |> hmac_sha256("aws4_request")

    signature = Base.encode16(hmac_sha256_bin(signing_key, string_to_sign), case: :lower)

    authorization =
      "#{algorithm} Credential=#{creds.access_key}/#{credential_scope}, " <>
        "SignedHeaders=#{signed_headers}, Signature=#{signature}"

    all_headers =
      extra_headers ++
        [
          {"host", host},
          {"x-amz-date", datetime_stamp},
          {"authorization", authorization},
          {"user-agent", @user_agent}
        ] ++
        (if creds.session_token do
           [{"x-amz-security-token", creds.session_token}]
         else
           []
         end)

    all_headers
  end

  defp hash_hex(data) do
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  end

  defp hmac_sha256(key, data) when is_binary(key) do
    :crypto.mac(:hmac, :sha256, key, data)
  end

  defp hmac_sha256_bin(key, data) when is_binary(key) do
    :crypto.mac(:hmac, :sha256, key, data)
  end

  # ── Retry ─────────────────────────────────────────────────────────────

  defp with_retry(config, operation) do
    do_retry(config, operation, 1)
  end

  defp do_retry(config, _operation, attempt) when attempt > config.max_retries + 1 do
    {:error, %{status: :network, type: "max_retries", message: "Exceeded max retries", headers: %{}}}
  end

  defp do_retry(config, operation, attempt) do
    case operation.() do
      {:ok, _} = ok -> ok

      {:error, %{status: s}} when s in [408, 409] ->
        Process.sleep(backoff(attempt))
        do_retry(config, operation, attempt + 1)

      {:error, %{status: 429, headers: h} = err} ->
        if attempt > config.max_retries do
          {:error, err}
        else
          Process.sleep(backoff_with_header(h, attempt))
          do_retry(config, operation, attempt + 1)
        end

      {:error, %{status: s} = err} when is_integer(s) and s >= 500 ->
        if attempt > config.max_retries do
          {:error, err}
        else
          Process.sleep(backoff(attempt))
          do_retry(config, operation, attempt + 1)
        end

      {:error, %{status: :network} = err} ->
        if attempt > config.max_retries do
          {:error, err}
        else
          Process.sleep(backoff(attempt))
          do_retry(config, operation, attempt + 1)
        end

      {:error, _} = terminal -> terminal
    end
  end

  defp backoff(attempt) do
    base = min(@base_delay_ms * Integer.pow(2, attempt - 1), @max_delay_ms)
    base + trunc(:rand.uniform() * 0.25 * base)
  end

  defp backoff_with_header(headers, attempt) do
    case Map.get(headers, "retry-after") do
      nil -> backoff(attempt)
      v ->
        case Integer.parse(v) do
          {s, ""} -> s * 1_000
          _ -> backoff(attempt)
        end
    end
  end

  # ── Credentials / config helpers ──────────────────────────────────────

  defp build_creds(opts) do
    %{
      access_key:
        Keyword.get(opts, :aws_access_key_id) ||
          System.get_env("AWS_ACCESS_KEY_ID") || "",
      secret_key:
        Keyword.get(opts, :aws_secret_access_key) ||
          System.get_env("AWS_SECRET_ACCESS_KEY") || "",
      session_token:
        Keyword.get(opts, :aws_session_token) || System.get_env("AWS_SESSION_TOKEN"),
      region:
        Keyword.get(opts, :aws_region) ||
          System.get_env("AWS_REGION") ||
          System.get_env("AWS_DEFAULT_REGION") ||
          @default_region
    }
  end

  defp build_config(opts) do
    %{
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      max_retries: Keyword.get(opts, :max_retries, @default_max_retries)
    }
  end

  defp build_http_error(status, body, resp_headers) do
    {type, message} =
      case body do
        %{"message" => m} -> {"bedrock_error", m}
        b when is_binary(b) ->
          case Jason.decode(b) do
            {:ok, %{"message" => m}} -> {"bedrock_error", m}
            _ -> {"http_error", "HTTP #{status}"}
          end
        _ -> {"http_error", "HTTP #{status}"}
      end

    %{status: status, type: type, message: message, headers: resp_headers_to_map(resp_headers)}
  end

  defp resp_headers_to_map(headers) when is_list(headers), do: Map.new(headers, fn {k, v} -> {k, v} end)
  defp resp_headers_to_map(h) when is_map(h), do: h
  defp resp_headers_to_map(_), do: %{}
end
