defmodule ClaudeCode.Services.API.Providers.Vertex do
  @moduledoc """
  Provider implementation for Google Cloud Vertex AI.

  Routes requests to the Vertex AI `predict` / `streamRawPredict` endpoints
  using Anthropic's native Claude models hosted on Vertex.

  ## Authentication

  Checked in order:
  1. `:access_token` opt — explicit pre-obtained OAuth2 access token
  2. `ANTHROPIC_VERTEX_ACCESS_TOKEN` environment variable
  3. Application Default Credentials (ADC) via `gcloud auth application-default login`
     or a service account key at `GOOGLE_APPLICATION_CREDENTIALS`

  ADC token refresh is attempted once using the `gcloud` CLI if the token is
  not available in the environment. For production deployments, pre-obtain and
  pass the token directly.

  ## Configuration opts

    * `:access_token` — GCP OAuth2 access token
    * `:project_id` — GCP project ID (falls back to `ANTHROPIC_VERTEX_PROJECT_ID`)
    * `:region` — Vertex AI region (falls back to `CLOUD_ML_REGION`, then `ANTHROPIC_VERTEX_REGION`, then "us-east5")
    * `:model` — Anthropic model ID; auto-mapped to Vertex publisher model path
    * `:max_tokens` — maximum output tokens
    * `:system` — system prompt
    * `:tools` — tool definitions in Anthropic format
    * `:tool_choice` — tool choice in Anthropic format
    * `:thinking` — thinking config map
    * `:betas` — beta feature strings
    * `:timeout_ms` — HTTP request timeout (default: 600_000)
    * `:max_retries` — max retry attempts (default: 10)

  ## Endpoint format

      https://{region}-aiplatform.googleapis.com/v1/projects/{project}/locations/{region}/publishers/anthropic/models/{model}:streamRawPredict

  ## Model ID mapping

  Anthropic model IDs are translated to Vertex publisher model paths:

      claude-sonnet-4-5  →  claude-sonnet-4-5@20250514
      claude-opus-4-5    →  claude-opus-4-5@20250514
      claude-haiku-4-5   →  claude-haiku-4-5@20250514

  Pass a model path that already contains `@` to bypass the mapping.
  """

  use ClaudeCode.Services.API.Provider

  require Logger

  alias ClaudeCode.Services.API.Streaming

  @default_region "us-east5"
  @base_url_template "https://{region}-aiplatform.googleapis.com"
  @stream_path_template "/v1/projects/{project}/locations/{region}/publishers/anthropic/models/{model}:streamRawPredict"
  @predict_path_template "/v1/projects/{project}/locations/{region}/publishers/anthropic/models/{model}:rawPredict"
  @default_timeout_ms 600_000
  @default_max_retries 10
  @base_delay_ms 500
  @max_delay_ms 32_000
  @user_agent "ClaudeCode-Elixir/0.1.0"

  # ── Provider callbacks ─────────────────────────────────────────────────

  @impl ClaudeCode.Services.API.Provider
  def name, do: "vertex"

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
    model = Keyword.get(opts, :model, "claude-sonnet-4-5")
    vertex_model = to_vertex_model(model)
    body = build_body(messages, tools, opts, model, stream: false)
    path = build_predict_path(creds.project_id, creds.region, vertex_model)
    url = build_url(creds.region) <> path

    with_retry(config, fn ->
      do_request(creds, url, body)
    end)
  end

  @impl ClaudeCode.Services.API.Provider
  def stream_message(messages, tools, opts) do
    creds = build_creds(opts)
    config = build_config(opts)
    callback = Keyword.fetch!(opts, :callback)
    model = Keyword.get(opts, :model, "claude-sonnet-4-5")
    vertex_model = to_vertex_model(model)
    body = build_body(messages, tools, opts, model, stream: true)
    path = build_stream_path(creds.project_id, creds.region, vertex_model)
    url = build_url(creds.region) <> path

    with_retry(config, fn ->
      do_stream_request(creds, url, body, model, callback, config)
    end)
  end

  # ── HTTP execution ─────────────────────────────────────────────────────

  defp do_request(creds, url, body) do
    headers = build_headers(creds.access_token)
    Logger.debug("[Vertex] POST #{url}")

    case Req.post(url,
           headers: headers,
           json: body,
           receive_timeout: 600_000,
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

  defp do_stream_request(creds, url, body, model, callback, config) do
    headers = build_headers(creds.access_token)
    stream_state = Streaming.new()
    start_ms = System.monotonic_time(:millisecond)
    message_id = "msg_vertex_#{System.os_time(:millisecond)}"

    Logger.debug("[Vertex] POST #{url} (streaming)")

    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        result =
          Req.post(url,
            headers: headers,
            json: body,
            receive_timeout: config.timeout_ms,
            retry: false,
            into: fn {:data, chunk}, {req, resp} ->
              send(parent, {ref, :chunk, chunk})
              {:cont, {req, resp}}
            end
          )

        send(parent, {ref, :done, result})
      end)

    # Inject synthetic message_start so the Streaming state machine initialises
    init_data = %{
      "message" => %{
        "id" => message_id,
        "type" => "message",
        "role" => "assistant",
        "content" => [],
        "model" => model,
        "stop_reason" => nil,
        "stop_sequence" => nil,
        "usage" => %{"input_tokens" => 0, "output_tokens" => 0}
      }
    }

    {stream_state, _} =
      case Streaming.apply_event(stream_state, "message_start", init_data) do
        {:ok, updated, _} -> {updated, nil}
        {:error, _} -> {stream_state, nil}
      end

    final_result =
      consume_vertex_stream(ref, stream_state, callback, start_ms)

    case Task.yield(task, config.timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} -> :ok
      nil -> Logger.warning("[Vertex] Streaming task did not finish within timeout; killed")
      {:exit, reason} -> Logger.warning("[Vertex] Streaming task exited: #{inspect(reason)}")
    end

    final_result
  end

  # Vertex AI streaming uses standard Anthropic SSE format (same as the direct
  # Anthropic API) — this is one of the nice properties of using the Claude models
  # on Vertex. We can feed chunks directly to the shared Streaming state machine.
  defp consume_vertex_stream(ref, state, callback, start_ms) do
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
            consume_vertex_stream(ref, new_state, callback, start_ms)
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
              message: "Vertex stream ended without completing the message",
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

  # ── Request body ──────────────────────────────────────────────────────

  defp build_body(messages, tools, opts, model, extra) do
    stream = Keyword.get(extra, :stream, false)
    max_tokens = Keyword.get(opts, :max_tokens, max_tokens(model))
    system = Keyword.get(opts, :system)
    temperature = Keyword.get(opts, :temperature)
    betas = Keyword.get(opts, :betas, [])

    body = %{
      "anthropic_version" => "vertex-2023-10-16",
      "messages" => normalise_messages(messages),
      "max_tokens" => max_tokens,
      "stream" => stream
    }

    body = if system, do: Map.put(body, "system", encode_system(system)), else: body
    body = if temperature, do: Map.put(body, "temperature", temperature), else: body

    body =
      if tools != [] do
        tc = Keyword.get(opts, :tool_choice)
        body = Map.put(body, "tools", encode_tools(tools))
        if tc, do: Map.put(body, "tool_choice", encode_tool_choice(tc)), else: body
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
    Enum.reduce(block, %{}, fn
      {k, v}, acc when is_atom(k) -> Map.put(acc, to_string(k), normalise_value(v))
      {k, v}, acc -> Map.put(acc, k, normalise_value(v))
    end)
  end

  defp normalise_block(v), do: v

  defp normalise_value(v) when is_atom(v), do: to_string(v)
  defp normalise_value(v) when is_map(v), do: normalise_block(v)
  defp normalise_value(v) when is_list(v), do: Enum.map(v, &normalise_value/1)
  defp normalise_value(v), do: v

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

  defp parse_response(body, _) when is_binary(body) do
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

  @model_versions %{
    "claude-opus-4-5" => "claude-opus-4-5@20250514",
    "claude-sonnet-4-5" => "claude-sonnet-4-5@20250514",
    "claude-haiku-4-5" => "claude-haiku-4-5@20250514",
    "claude-3-7-sonnet-20250219" => "claude-3-7-sonnet@20250219",
    "claude-3-5-sonnet-20241022" => "claude-3-5-sonnet-v2@20241022",
    "claude-3-5-haiku-20241022" => "claude-3-5-haiku@20241022",
    "claude-3-opus-20240229" => "claude-3-opus@20240229"
  }

  defp to_vertex_model(model) do
    cond do
      # Already has a version pinned
      String.contains?(model, "@") -> model
      mapped = Map.get(@model_versions, model) -> mapped
      true -> model
    end
  end

  # ── URL / path builders ───────────────────────────────────────────────

  defp build_url(region) do
    String.replace(@base_url_template, "{region}", region)
  end

  defp build_stream_path(project, region, model) do
    @stream_path_template
    |> String.replace("{project}", URI.encode(project))
    |> String.replace("{region}", region)
    |> String.replace("{model}", URI.encode(model))
  end

  defp build_predict_path(project, region, model) do
    @predict_path_template
    |> String.replace("{project}", URI.encode(project))
    |> String.replace("{region}", region)
    |> String.replace("{model}", URI.encode(model))
  end

  # ── GCP token retrieval ───────────────────────────────────────────────

  # Obtain a GCP access token. Tries three sources in order:
  # 1. Explicit `:access_token` opt
  # 2. `ANTHROPIC_VERTEX_ACCESS_TOKEN` environment variable
  # 3. `gcloud auth print-access-token` subprocess
  defp get_access_token(opts) do
    cond do
      token = Keyword.get(opts, :access_token) ->
        token

      token = System.get_env("ANTHROPIC_VERTEX_ACCESS_TOKEN") ->
        token

      true ->
        case run_gcloud_token() do
          {:ok, token} -> token
          {:error, _} -> ""
        end
    end
  end

  defp run_gcloud_token do
    case System.cmd("gcloud", ["auth", "print-access-token"], stderr_to_stdout: false) do
      {output, 0} -> {:ok, String.trim(output)}
      _ -> {:error, "gcloud not available or not authenticated"}
    end
  rescue
    _ -> {:error, "gcloud not available"}
  end

  # ── Retry ─────────────────────────────────────────────────────────────

  defp with_retry(config, operation) do
    do_retry(config, operation, 1)
  end

  defp do_retry(config, _op, attempt) when attempt > config.max_retries + 1 do
    {:error, %{status: :network, type: "max_retries", message: "Exceeded max retries", headers: %{}}}
  end

  defp do_retry(config, operation, attempt) do
    case operation.() do
      {:ok, _} = ok -> ok

      {:error, %{status: s}} when s in [408, 409] ->
        Process.sleep(backoff(attempt))
        do_retry(config, operation, attempt + 1)

      {:error, %{status: 429, headers: h} = err} ->
        if attempt > config.max_retries, do: {:error, err}, else: (
          Process.sleep(backoff_with_header(h, attempt))
          do_retry(config, operation, attempt + 1)
        )

      {:error, %{status: s} = err} when is_integer(s) and s >= 500 ->
        if attempt > config.max_retries, do: {:error, err}, else: (
          Process.sleep(backoff(attempt))
          do_retry(config, operation, attempt + 1)
        )

      {:error, %{status: :network} = err} ->
        if attempt > config.max_retries, do: {:error, err}, else: (
          Process.sleep(backoff(attempt))
          do_retry(config, operation, attempt + 1)
        )

      {:error, _} = t -> t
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
      access_token: get_access_token(opts),
      project_id:
        Keyword.get(opts, :project_id) ||
          System.get_env("ANTHROPIC_VERTEX_PROJECT_ID") ||
          System.get_env("GCLOUD_PROJECT") || "",
      region:
        Keyword.get(opts, :region) ||
          model_specific_region(Keyword.get(opts, :model)) ||
          System.get_env("CLOUD_ML_REGION") ||
          System.get_env("ANTHROPIC_VERTEX_REGION") ||
          @default_region
    }
  end

  # Per-model region overrides, matching the upstream JS implementation
  defp model_specific_region(nil), do: nil

  defp model_specific_region(model) do
    cond do
      String.contains?(model, "claude-3-5-haiku") ->
        System.get_env("VERTEX_REGION_CLAUDE_3_5_HAIKU")

      String.contains?(model, "claude-haiku-4-5") ->
        System.get_env("VERTEX_REGION_CLAUDE_HAIKU_4_5")

      String.contains?(model, "claude-3-5-sonnet") ->
        System.get_env("VERTEX_REGION_CLAUDE_3_5_SONNET")

      String.contains?(model, "claude-3-7-sonnet") ->
        System.get_env("VERTEX_REGION_CLAUDE_3_7_SONNET")

      true ->
        nil
    end
  end

  defp build_config(opts) do
    %{
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      max_retries: Keyword.get(opts, :max_retries, @default_max_retries)
    }
  end

  defp build_headers(access_token) do
    [
      {"authorization", "Bearer #{access_token}"},
      {"content-type", "application/json"},
      {"user-agent", @user_agent}
    ]
  end

  defp build_http_error(status, body, resp_headers) do
    {type, message} =
      case body do
        %{"error" => %{"message" => m}} -> {"vertex_error", m}
        %{"error" => %{"status" => s, "message" => m}} -> {s, m}
        b when is_binary(b) ->
          case Jason.decode(b) do
            {:ok, %{"error" => %{"message" => m}}} -> {"vertex_error", m}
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
