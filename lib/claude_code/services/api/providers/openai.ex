defmodule ClaudeCode.Services.API.Providers.OpenAI do
  @moduledoc """
  Provider implementation for OpenAI-compatible APIs (GPT-4, o-series, etc.).

  Translates between the canonical Anthropic message format and the OpenAI
  Chat Completions API format, including:

  - Anthropic messages → OpenAI `messages` array
  - Anthropic `tool_use` / `tool_result` blocks ↔ OpenAI `function_call` /
    `tool_calls` / `tool` role messages
  - Anthropic `thinking` blocks ↔ OpenAI reasoning content (o-series models)
  - Anthropic `input_schema` → OpenAI `parameters`
  - SSE stream events translated back to Anthropic format so the shared
    `Streaming` state machine handles them unchanged

  ## Authentication

  Set `OPENAI_API_KEY` environment variable or pass `:api_key` opt.

  ## Configuration opts

    * `:api_key` — OpenAI API key (falls back to `OPENAI_API_KEY` env)
    * `:base_url` — override API base URL (default: https://api.openai.com)
    * `:model` — OpenAI model ID (default: gpt-4o)
    * `:max_tokens` — maximum output tokens
    * `:system` — system prompt string or list of content blocks
    * `:tools` — list of tool definitions in Anthropic format
    * `:tool_choice` — tool choice map in Anthropic format
    * `:temperature` — sampling temperature
    * `:timeout_ms` — HTTP request timeout (default: 600_000)
    * `:max_retries` — max retry attempts (default: 10)

  ## Model mapping

  Claude model names are automatically mapped to OpenAI equivalents:
  - `*opus*` → `gpt-4o` (most capable)
  - `*sonnet*` → `gpt-4o`
  - `*haiku*` → `gpt-4o-mini`

  Pass a literal OpenAI model name to bypass mapping.
  """

  use ClaudeCode.Services.API.Provider

  require Logger

  alias ClaudeCode.Services.API.Streaming

  @default_base_url "https://api.openai.com"
  @chat_path "/v1/chat/completions"
  @default_model "gpt-4o"
  @default_timeout_ms 600_000
  @default_max_retries 10
  @base_delay_ms 500
  @max_delay_ms 32_000
  @user_agent "ClaudeCode-Elixir/0.1.0"

  # ── Provider callbacks ─────────────────────────────────────────────────

  @impl ClaudeCode.Services.API.Provider
  def name, do: "openai"

  @impl ClaudeCode.Services.API.Provider
  def supports_thinking?, do: true

  @impl ClaudeCode.Services.API.Provider
  def supports_tools?, do: true

  @impl ClaudeCode.Services.API.Provider
  def max_tokens(model) do
    cond do
      String.contains?(model, "o1") -> 32_768
      String.contains?(model, "o3") -> 100_000
      String.contains?(model, "gpt-4o-mini") -> 16_384
      String.contains?(model, "gpt-4") -> 16_384
      true -> 4_096
    end
  end

  @impl ClaudeCode.Services.API.Provider
  def create_message(messages, tools, opts) do
    api_key = api_key(opts)
    config = build_config(opts)
    model = resolve_model(Keyword.get(opts, :model, @default_model))
    oai_body = build_openai_body(messages, tools, opts, model, stream: false)

    with_retry(config, fn ->
      do_request(api_key, config, oai_body)
    end)
  end

  @impl ClaudeCode.Services.API.Provider
  def stream_message(messages, tools, opts) do
    api_key = api_key(opts)
    config = build_config(opts)
    callback = Keyword.fetch!(opts, :callback)
    model = resolve_model(Keyword.get(opts, :model, @default_model))
    oai_body = build_openai_body(messages, tools, opts, model, stream: true)

    with_retry(config, fn ->
      do_stream_request(api_key, config, oai_body, model, callback)
    end)
  end

  # ── HTTP execution ─────────────────────────────────────────────────────

  defp do_request(api_key, config, body) do
    url = config.base_url <> @chat_path
    headers = build_headers(api_key)

    Logger.debug("[OpenAI] POST #{url} model=#{body["model"]}")

    case Req.post(url,
           headers: headers,
           json: body,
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
        {:error,
         %{
           status: :network,
           type: "connection_error",
           message: "Network error: #{inspect(reason)}",
           headers: %{}
         }}

      {:error, reason} ->
        {:error,
         %{status: :network, type: "unknown", message: inspect(reason), headers: %{}}}
    end
  end

  defp do_stream_request(api_key, config, body, model, callback) do
    url = config.base_url <> @chat_path
    headers = build_headers(api_key)
    stream_state = Streaming.new()
    start_ms = System.monotonic_time(:millisecond)

    Logger.debug("[OpenAI] POST #{url} (streaming) model=#{body["model"]}")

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

    # message_id is synthesized — we don't know it until we parse the first chunk
    message_id = "msg_openai_#{System.os_time(:millisecond)}"

    # Inject a synthetic Anthropic message_start so the shared Streaming module
    # initialises its state correctly.
    synthetic_start =
      Jason.encode!(%{
        type: "message_start",
        message: %{
          id: message_id,
          type: "message",
          role: "assistant",
          content: [],
          model: model,
          stop_reason: nil,
          stop_sequence: nil,
          usage: %{input_tokens: 0, output_tokens: 0}
        }
      })

    # Inject the synthetic start + ping
    initial_events = [{"message_start", Jason.decode!(synthetic_start)["message"] |> then(&%{"message" => &1})}]

    {stream_state, _} =
      Enum.reduce(initial_events, {stream_state, nil}, fn {type, data}, {s, _} ->
        case Streaming.apply_event(s, type, data) do
          {:ok, updated, block} -> {updated, block}
          {:error, _} -> {s, nil}
        end
      end)

    final_result =
      consume_openai_stream(ref, stream_state, callback, start_ms, message_id, false, false)

    case Task.yield(task, config.timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} -> :ok
      nil -> Logger.warning("[OpenAI] Streaming task did not finish within timeout; killed")
      {:exit, reason} -> Logger.warning("[OpenAI] Streaming task exited: #{inspect(reason)}")
    end

    final_result
  end

  # Consumes raw OpenAI SSE chunks and translates them to Anthropic events before
  # feeding them into the shared Streaming state machine.
  defp consume_openai_stream(ref, state, callback, start_ms, message_id, had_tool_calls, had_reasoning) do
    receive do
      {^ref, :chunk, chunk} ->
        # Parse raw OpenAI SSE lines into {event_type, data} tuples in Anthropic format
        {anthropic_events, had_tool_calls2, had_reasoning2} =
          translate_openai_chunk(chunk, message_id, had_tool_calls, had_reasoning)

        {new_state, result} =
          Enum.reduce_while(anthropic_events, {state, :continue}, fn {type, data}, {s, _} ->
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
            consume_openai_stream(ref, new_state, callback, start_ms, message_id, had_tool_calls2, had_reasoning2)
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
        err = %{status: :network, type: "unknown", message: inspect(reason), headers: %{}}
        callback.({:error, err})
        {:error, err}
    end
  end

  # ── OpenAI SSE → Anthropic SSE translation ────────────────────────────

  # Translates a raw OpenAI SSE chunk into a list of Anthropic-format
  # {event_type, data_map} tuples.
  # Returns {events, had_tool_calls, had_reasoning}
  defp translate_openai_chunk(chunk, message_id, had_tool_calls, had_reasoning) do
    lines = String.split(chunk, "\n")

    Enum.reduce(lines, {[], had_tool_calls, had_reasoning}, fn line, {acc, tools, reasoning} ->
      trimmed = String.trim(line)

      cond do
        trimmed == "" or String.starts_with?(trimmed, ":") ->
          {acc, tools, reasoning}

        String.starts_with?(trimmed, "data: ") ->
          data_str = String.slice(trimmed, 6..-1//1)

          if data_str == "[DONE]" do
            # Emit message_stop
            stop_reason = if tools, do: "tool_use", else: "end_turn"
            events = [
              {"message_delta",
               %{
                 "delta" => %{"stop_reason" => stop_reason, "stop_sequence" => nil},
                 "usage" => %{"output_tokens" => 0}
               }},
              {"message_stop", %{"type" => "message_stop"}}
            ]

            {acc ++ events, tools, reasoning}
          else
            case Jason.decode(data_str) do
              {:ok, oai_event} ->
                {new_events, new_tools, new_reasoning} =
                  translate_openai_event(oai_event, message_id, tools, reasoning)

                {acc ++ new_events, new_tools, new_reasoning}

              {:error, _} ->
                {acc, tools, reasoning}
            end
          end

        true ->
          {acc, tools, reasoning}
      end
    end)
  end

  # Translate a single parsed OpenAI chat completion chunk into Anthropic events.
  # OpenAI streaming format: choices[0].delta.{content, tool_calls, reasoning}
  defp translate_openai_event(
         %{"choices" => [%{"delta" => delta, "finish_reason" => finish_reason} | _]} = _event,
         _message_id,
         had_tool_calls,
         had_reasoning
       ) do
    events = []

    # Text content delta
    {events, had_tool_calls, had_reasoning} =
      case Map.get(delta, "content") do
        nil ->
          {events, had_tool_calls, had_reasoning}

        text when is_binary(text) and text != "" ->
          start_event =
            {"content_block_start",
             %{
               "type" => "content_block_start",
               "index" => 0,
               "content_block" => %{"type" => "text", "text" => ""}
             }}

          delta_event =
            {"content_block_delta",
             %{
               "type" => "content_block_delta",
               "index" => 0,
               "delta" => %{"type" => "text_delta", "text" => text}
             }}

          {events ++ [start_event, delta_event], had_tool_calls, had_reasoning}

        _ ->
          {events, had_tool_calls, had_reasoning}
      end

    # Reasoning delta (o-series models)
    {events, had_tool_calls, had_reasoning} =
      case Map.get(delta, "reasoning") do
        nil ->
          {events, had_tool_calls, had_reasoning}

        reasoning when is_binary(reasoning) and reasoning != "" ->
          block_start =
            unless had_reasoning do
              [
                {"content_block_start",
                 %{
                   "type" => "content_block_start",
                   "index" => 0,
                   "content_block" => %{"type" => "thinking", "thinking" => ""}
                 }}
              ]
            else
              []
            end

          delta_event =
            {"content_block_delta",
             %{
               "type" => "content_block_delta",
               "index" => 0,
               "delta" => %{"type" => "thinking_delta", "thinking" => reasoning}
             }}

          {events ++ block_start ++ [delta_event], had_tool_calls, true}

        _ ->
          {events, had_tool_calls, had_reasoning}
      end

    # Tool call deltas
    {events, had_tool_calls} =
      case Map.get(delta, "tool_calls") do
        nil ->
          {events, had_tool_calls}

        tool_calls when is_list(tool_calls) ->
          {tc_events, _} =
            Enum.reduce(tool_calls, {[], 0}, fn tc, {ev, _} ->
              index = Map.get(tc, "index", 0)
              call_id = get_in(tc, ["id"]) || "call_#{index}"
              func = Map.get(tc, "function", %{})
              name = Map.get(func, "name", "")
              args_delta = Map.get(func, "arguments", "")

              new_ev =
                cond do
                  name != "" ->
                    # New tool call starting
                    [
                      {"content_block_start",
                       %{
                         "type" => "content_block_start",
                         "index" => index + 1,
                         "content_block" => %{
                           "type" => "tool_use",
                           "id" => call_id,
                           "name" => name,
                           "input" => ""
                         }
                       }}
                    ]

                  args_delta != "" ->
                    [
                      {"content_block_delta",
                       %{
                         "type" => "content_block_delta",
                         "index" => index + 1,
                         "delta" => %{"type" => "input_json_delta", "partial_json" => args_delta}
                       }}
                    ]

                  true ->
                    []
                end

              {ev ++ new_ev, index}
            end)

          {events ++ tc_events, true}
      end

    # finish_reason signals stream completion — close any open blocks
    events =
      case finish_reason do
        nil ->
          events

        reason ->
          stop_event = {"content_block_stop", %{"type" => "content_block_stop", "index" => 0}}

          _ = reason
          events ++ [stop_event]
      end

    {events, had_tool_calls, had_reasoning}
  end

  defp translate_openai_event(_event, _message_id, had_tool_calls, had_reasoning) do
    {[], had_tool_calls, had_reasoning}
  end

  # ── Request translation: Anthropic → OpenAI ───────────────────────────

  defp build_openai_body(messages, tools, opts, model, extra) do
    system = Keyword.get(opts, :system)
    temperature = Keyword.get(opts, :temperature)
    max_tokens = Keyword.get(opts, :max_tokens, max_tokens(model))
    stream = Keyword.get(extra, :stream, false)

    # Build the OpenAI messages array
    oai_messages = translate_messages(messages, system)

    body = %{
      "model" => model,
      "messages" => oai_messages,
      "max_tokens" => max_tokens,
      "stream" => stream
    }

    body = if temperature, do: Map.put(body, "temperature", temperature), else: body

    # Translate tools
    body =
      if tools != [] do
        oai_tools = translate_tools(tools)
        body = Map.put(body, "tools", oai_tools)
        Map.put(body, "tool_choice", translate_tool_choice(Keyword.get(opts, :tool_choice)))
      else
        body
      end

    # o-series reasoning (thinking)
    body =
      case Keyword.get(opts, :thinking) do
        nil ->
          body

        thinking ->
          budget = Map.get(thinking, :budget_tokens) || Map.get(thinking, "budget_tokens") || 1024
          Map.put(body, "reasoning_effort", budget_to_effort(budget))
      end

    body
  end

  defp translate_messages(messages, system) do
    # Prepend system message if provided
    system_messages =
      case system do
        nil ->
          []

        s when is_binary(s) ->
          [%{"role" => "system", "content" => s}]

        blocks when is_list(blocks) ->
          text =
            blocks
            |> Enum.filter(fn b ->
              Map.get(b, :type) == :text or Map.get(b, "type") == "text"
            end)
            |> Enum.map(fn b -> Map.get(b, :text) || Map.get(b, "text", "") end)
            |> Enum.join("\n")

          if text != "", do: [%{"role" => "system", "content" => text}], else: []
      end

    user_messages =
      Enum.flat_map(messages, fn msg ->
        role = Map.get(msg, :role) || Map.get(msg, "role")
        content = Map.get(msg, :content) || Map.get(msg, "content")
        translate_message(role, content)
      end)

    system_messages ++ user_messages
  end

  defp translate_message("user", content) when is_binary(content) do
    [%{"role" => "user", "content" => content}]
  end

  defp translate_message("user", blocks) when is_list(blocks) do
    # Separate tool_result blocks (go to "tool" role) from normal content
    {tool_results, normal} =
      Enum.split_with(blocks, fn b ->
        Map.get(b, :type) == :tool_result or Map.get(b, "type") == "tool_result"
      end)

    tool_msgs =
      Enum.map(tool_results, fn b ->
        call_id = Map.get(b, :tool_use_id) || Map.get(b, "tool_use_id", "")
        output = extract_tool_result_text(b)
        %{"role" => "tool", "tool_call_id" => call_id, "content" => output}
      end)

    user_msgs =
      case Enum.flat_map(normal, &translate_content_block/1) do
        [] -> []
        parts -> [%{"role" => "user", "content" => parts}]
      end

    # tool messages come first so OpenAI sees them before the next user turn
    tool_msgs ++ user_msgs
  end

  defp translate_message("assistant", content) when is_binary(content) do
    [%{"role" => "assistant", "content" => content}]
  end

  defp translate_message("assistant", blocks) when is_list(blocks) do
    # Separate tool_use blocks from text/thinking
    {tool_use_blocks, text_blocks} =
      Enum.split_with(blocks, fn b ->
        Map.get(b, :type) == :tool_use or Map.get(b, "type") == "tool_use"
      end)

    content_parts =
      Enum.flat_map(text_blocks, fn b ->
        case Map.get(b, :type) || Map.get(b, "type") do
          t when t in [:text, "text"] ->
            [%{"type" => "text", "text" => Map.get(b, :text) || Map.get(b, "text", "")}]

          t when t in [:thinking, "thinking"] ->
            thinking = Map.get(b, :thinking) || Map.get(b, "thinking", "")
            if thinking != "" do
              [%{"type" => "thinking", "thinking" => thinking}]
            else
              []
            end

          _ ->
            []
        end
      end)

    tool_calls =
      Enum.map(tool_use_blocks, fn b ->
        id = Map.get(b, :id) || Map.get(b, "id", "")
        name = Map.get(b, :name) || Map.get(b, "name", "")
        input = Map.get(b, :input) || Map.get(b, "input", %{})

        %{
          "id" => id,
          "type" => "function",
          "function" => %{
            "name" => name,
            "arguments" => Jason.encode!(input)
          }
        }
      end)

    msg = %{"role" => "assistant"}

    msg =
      case content_parts do
        [] -> msg
        parts -> Map.put(msg, "content", parts)
      end

    msg =
      case tool_calls do
        [] -> msg
        calls -> Map.put(msg, "tool_calls", calls)
      end

    [msg]
  end

  defp translate_message(role, content) when is_binary(content) do
    [%{"role" => role, "content" => content}]
  end

  defp translate_message(_role, _content), do: []

  defp translate_content_block(block) do
    case Map.get(block, :type) || Map.get(block, "type") do
      t when t in [:text, "text"] ->
        [%{"type" => "text", "text" => Map.get(block, :text) || Map.get(block, "text", "")}]

      t when t in [:image, "image"] ->
        source = Map.get(block, :source) || Map.get(block, "source", %{})
        media_type = Map.get(source, :media_type) || Map.get(source, "media_type", "image/jpeg")
        data = Map.get(source, :data) || Map.get(source, "data", "")
        url = "data:#{media_type};base64,#{data}"

        [
          %{
            "type" => "image_url",
            "image_url" => %{"url" => url}
          }
        ]

      _ ->
        []
    end
  end

  defp extract_tool_result_text(block) do
    content = Map.get(block, :content) || Map.get(block, "content")

    cond do
      is_binary(content) ->
        content

      is_list(content) ->
        content
        |> Enum.flat_map(fn b ->
          case Map.get(b, :type) || Map.get(b, "type") do
            t when t in [:text, "text"] ->
              [Map.get(b, :text) || Map.get(b, "text", "")]

            _ ->
              []
          end
        end)
        |> Enum.join("\n")

      true ->
        ""
    end
  end

  defp translate_tools(tools) do
    Enum.map(tools, fn tool ->
      name = Map.get(tool, :name) || Map.get(tool, "name", "")
      description = Map.get(tool, :description) || Map.get(tool, "description", "")
      schema = Map.get(tool, :input_schema) || Map.get(tool, "input_schema", %{"type" => "object", "properties" => %{}})

      %{
        "type" => "function",
        "function" => %{
          "name" => name,
          "description" => description,
          "parameters" => schema
        }
      }
    end)
  end

  defp translate_tool_choice(nil), do: "auto"

  defp translate_tool_choice(%{type: :auto}), do: "auto"
  defp translate_tool_choice(%{type: :any}), do: "required"
  defp translate_tool_choice(%{type: :none}), do: "none"
  defp translate_tool_choice(%{type: :tool, name: name}), do: %{"type" => "function", "function" => %{"name" => name}}
  defp translate_tool_choice(%{"type" => "auto"}), do: "auto"
  defp translate_tool_choice(%{"type" => "any"}), do: "required"
  defp translate_tool_choice(%{"type" => "none"}), do: "none"
  defp translate_tool_choice(%{"type" => "tool", "name" => name}), do: %{"type" => "function", "function" => %{"name" => name}}
  defp translate_tool_choice(_), do: "auto"

  defp budget_to_effort(budget) when budget >= 10_000, do: "high"
  defp budget_to_effort(budget) when budget >= 2_000, do: "medium"
  defp budget_to_effort(_), do: "low"

  # ── Response translation: OpenAI → Anthropic ─────────────────────────

  defp parse_response(body, resp_headers) when is_map(body) do
    choices = Map.get(body, "choices", [])
    usage = Map.get(body, "usage", %{})
    model = Map.get(body, "model", "")

    {content, stop_reason} =
      case choices do
        [%{"message" => message, "finish_reason" => finish_reason} | _] ->
          blocks = translate_oai_message_to_content_blocks(message)
          reason = translate_finish_reason(finish_reason)
          {blocks, reason}

        _ ->
          {[], :end_turn}
      end

    response = %{
      id: Map.get(body, "id", ""),
      type: :message,
      role: :assistant,
      content: content,
      model: model,
      stop_reason: stop_reason,
      usage: %{
        input_tokens: Map.get(usage, "prompt_tokens", 0),
        output_tokens: Map.get(usage, "completion_tokens", 0),
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: 0
      }
    }

    {:ok, Map.put(response, :__headers__, resp_headers_to_map(resp_headers))}
  end

  defp parse_response(body, _headers) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> parse_response(decoded, %{})
      {:error, _} -> {:error, %{status: :parse_error, type: "parse_error", message: "Invalid JSON", headers: %{}}}
    end
  end

  defp translate_oai_message_to_content_blocks(message) do
    blocks = []

    # Text content
    blocks =
      case Map.get(message, "content") do
        nil -> blocks
        "" -> blocks
        text when is_binary(text) -> blocks ++ [%{type: :text, text: text}]
        _ -> blocks
      end

    # Reasoning (o-series)
    blocks =
      case Map.get(message, "reasoning") do
        nil -> blocks
        "" -> blocks
        reasoning when is_binary(reasoning) ->
          blocks ++ [%{type: :thinking, thinking: reasoning, signature: ""}]
        _ -> blocks
      end

    # Tool calls
    blocks =
      case Map.get(message, "tool_calls") do
        nil -> blocks
        calls ->
          tool_blocks =
            Enum.map(calls, fn call ->
              id = Map.get(call, "id", "")
              func = Map.get(call, "function", %{})
              name = Map.get(func, "name", "")
              args_str = Map.get(func, "arguments", "{}")

              input =
                case Jason.decode(args_str) do
                  {:ok, m} -> m
                  _ -> %{}
                end

              %{type: :tool_use, id: id, name: name, input: input}
            end)

          blocks ++ tool_blocks
      end

    blocks
  end

  defp translate_finish_reason("stop"), do: :end_turn
  defp translate_finish_reason("tool_calls"), do: :tool_use
  defp translate_finish_reason("length"), do: :max_tokens
  defp translate_finish_reason("content_filter"), do: :end_turn
  defp translate_finish_reason(nil), do: nil
  defp translate_finish_reason(_), do: :end_turn

  # ── Model mapping ──────────────────────────────────────────────────────

  @openai_models ~w(
    gpt-4o gpt-4o-mini gpt-4-turbo gpt-4
    o1 o1-mini o1-preview o3 o3-mini o4-mini
  )

  defp resolve_model(model) do
    if model in @openai_models or String.starts_with?(model, "gpt-") or
         String.starts_with?(model, "o1") or String.starts_with?(model, "o3") or
         String.starts_with?(model, "o4") do
      model
    else
      # Map Claude model names to OpenAI equivalents
      cond do
        String.contains?(model, "opus") -> "gpt-4o"
        String.contains?(model, "sonnet") -> "gpt-4o"
        String.contains?(model, "haiku") -> "gpt-4o-mini"
        true -> @default_model
      end
    end
  end

  # ── Retry ─────────────────────────────────────────────────────────────

  defp with_retry(config, operation) do
    do_retry(config, operation, 1)
  end

  defp do_retry(config, operation, attempt) when attempt > config.max_retries + 1 do
    {:error, %{status: :network, type: "max_retries", message: "Exceeded max retries", headers: %{}}}
  end

  defp do_retry(config, operation, attempt) do
    case operation.() do
      {:ok, _} = ok ->
        ok

      {:error, %{status: status} = error} when status in [408, 409] ->
        delay = backoff(attempt)
        Process.sleep(delay)
        do_retry(config, operation, attempt + 1)

      {:error, %{status: 429, headers: headers} = error} ->
        if attempt > config.max_retries do
          {:error, error}
        else
          delay = backoff_from_headers(headers, attempt)
          Process.sleep(delay)
          do_retry(config, operation, attempt + 1)
        end

      {:error, %{status: status} = error} when is_integer(status) and status >= 500 ->
        if attempt > config.max_retries do
          {:error, error}
        else
          delay = backoff(attempt)
          Process.sleep(delay)
          do_retry(config, operation, attempt + 1)
        end

      {:error, %{status: :network} = error} ->
        if attempt > config.max_retries do
          {:error, error}
        else
          delay = backoff(attempt)
          Process.sleep(delay)
          do_retry(config, operation, attempt + 1)
        end

      {:error, _} = terminal ->
        terminal
    end
  end

  defp backoff(attempt) do
    base = min(@base_delay_ms * Integer.pow(2, attempt - 1), @max_delay_ms)
    jitter = trunc(:rand.uniform() * 0.25 * base)
    base + jitter
  end

  defp backoff_from_headers(headers, attempt) do
    case Map.get(headers, "retry-after") do
      nil -> backoff(attempt)
      val ->
        case Integer.parse(val) do
          {seconds, ""} -> seconds * 1_000
          _ -> backoff(attempt)
        end
    end
  end

  # ── Auth / config helpers ─────────────────────────────────────────────

  defp api_key(opts) do
    Keyword.get(opts, :api_key) || System.get_env("OPENAI_API_KEY") || ""
  end

  defp build_config(opts) do
    %{
      base_url: Keyword.get(opts, :base_url, System.get_env("OPENAI_BASE_URL") || @default_base_url),
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      max_retries: Keyword.get(opts, :max_retries, @default_max_retries)
    }
  end

  defp build_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/json"},
      {"user-agent", @user_agent}
    ]
  end

  defp build_http_error(status, body, resp_headers) do
    {type, message} =
      case body do
        %{"error" => %{"type" => t, "message" => m}} -> {t, m}
        %{"error" => %{"message" => m}} -> {"api_error", m}
        body when is_binary(body) ->
          case Jason.decode(body) do
            {:ok, %{"error" => %{"message" => m}}} -> {"api_error", m}
            _ -> {"http_error", "HTTP #{status}"}
          end
        _ -> {"http_error", "HTTP #{status}"}
      end

    %{status: status, type: type, message: message, headers: resp_headers_to_map(resp_headers)}
  end

  defp resp_headers_to_map(headers) when is_list(headers) do
    Map.new(headers, fn {k, v} -> {k, v} end)
  end

  defp resp_headers_to_map(headers) when is_map(headers), do: headers
  defp resp_headers_to_map(_), do: %{}
end
