defmodule ClaudeCode.Utils.Hooks.ApiQueryHookHelper do
  @moduledoc """
  Factory for post-sampling hooks that make a side-channel API query.

  Ported from: src/utils/hooks/apiQueryHookHelper.ts

  `create_api_query_hook/1` wraps a declarative `ApiQueryHookConfig` map into
  a function compatible with `PostSamplingHooks.register/1`.

  The hook:
  1. Calls `config.should_run/1` — skips if false.
  2. Calls `config.build_messages/1` to produce the message list.
  3. Queries the model (without streaming) using `config.get_model/1`.
  4. Extracts the text content from the response.
  5. Calls `config.parse_response/2` to convert the text into a typed result.
  6. Calls `config.log_result/2` with either `{:success, ...}` or `{:error, ...}`.

  Errors from any step are caught and forwarded to `config.log_result`.

  ## ApiQueryHookConfig

  ```elixir
  %{
    name: "my_query",           # query source name (atom or string)
    should_run: fn ctx -> true end,
    build_messages: fn ctx -> [%{type: "user", content: "..."}] end,
    system_prompt: "...",       # optional; overrides context system prompt
    use_tools: false,           # optional; default true
    parse_response: fn content, _ctx -> content end,
    log_result: fn result, _ctx -> :ok end,
    get_model: fn _ctx -> "claude-haiku-4-5" end
  }
  ```

  ## ApiQueryResult

  ```elixir
  {:success, %{query_name: name, result: result, message_id: id, model: m, uuid: u}}
  {:error, %{query_name: name, error: exception, uuid: u}}
  ```
  """

  require Logger

  # ── Types ─────────────────────────────────────────────────────────────────

  @type api_query_hook_context :: %{
          messages: [map()],
          system_prompt: term(),
          user_context: %{String.t() => String.t()},
          system_context: %{String.t() => String.t()},
          tool_use_context: map(),
          query_source: String.t() | nil,
          query_message_count: non_neg_integer() | nil
        }

  @type api_query_result(result) ::
          {:success,
           %{
             query_name: String.t(),
             result: result,
             message_id: String.t(),
             model: String.t(),
             uuid: String.t()
           }}
          | {:error, %{query_name: String.t(), error: Exception.t(), uuid: String.t()}}

  @type api_query_hook_config(result) :: %{
          name: String.t(),
          should_run: (api_query_hook_context() -> boolean() | {:ok, boolean()}),
          build_messages: (api_query_hook_context() -> [map()]),
          system_prompt: String.t() | nil,
          use_tools: boolean() | nil,
          parse_response: (String.t(), api_query_hook_context() -> result),
          log_result: (api_query_result(result), api_query_hook_context() -> term()),
          get_model: (api_query_hook_context() -> String.t())
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Creates a post-sampling hook function from the given configuration.

  The returned function has arity 1, accepting an `api_query_hook_context` map,
  and is compatible with `PostSamplingHooks.register/1`.
  """
  @spec create_api_query_hook(api_query_hook_config(result)) :: (api_query_hook_context() -> :ok)
        when result: term()
  def create_api_query_hook(config) do
    fn context ->
      try do
        should_run = config.should_run.(context)

        if truthy?(should_run) do
          uuid = generate_uuid()
          messages = config.build_messages.(context)

          context_with_count = Map.put(context, :query_message_count, length(messages))

          system_prompt =
            if Map.get(config, :system_prompt) do
              config.system_prompt
            else
              context.system_prompt
            end

          use_tools = Map.get(config, :use_tools, true)
          tools = if use_tools, do: get_in(context, [:tool_use_context, :options, :tools]) || [], else: []

          model = config.get_model.(context_with_count)

          case query_model(messages, system_prompt, tools, model, context_with_count) do
            {:ok, response} ->
              content = extract_text_content(response)
              message_id = get_message_id(response)

              try do
                result = config.parse_response.(String.trim(content), context_with_count)

                config.log_result.(
                  {:success,
                   %{
                     query_name: config.name,
                     result: result,
                     message_id: message_id,
                     model: model,
                     uuid: uuid
                   }},
                  context_with_count
                )
              rescue
                parse_error ->
                  config.log_result.(
                    {:error,
                     %{
                       query_name: config.name,
                       error: parse_error,
                       uuid: uuid
                     }},
                    context_with_count
                  )
              end

            {:error, error} ->
              config.log_result.(
                {:error,
                 %{
                   query_name: config.name,
                   error: RuntimeError.exception(inspect(error)),
                   uuid: uuid
                 }},
                context_with_count
              )
          end
        end
      rescue
        error ->
          Logger.error("ApiQueryHook error (#{Map.get(config, :name, "unknown")}): #{Exception.message(error)}")
      end

      :ok
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec truthy?(term()) :: boolean()
  defp truthy?(true), do: true
  defp truthy?({:ok, true}), do: true
  defp truthy?(_), do: false

  @spec generate_uuid() :: String.t()
  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4), e::binary-size(12)>> = hex
      "#{a}-#{b}-#{c}-#{d}-#{e}"
    end)
  end

  @spec query_model([map()], term(), [map()], String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  defp query_model(messages, system_prompt, _tools, model, _context) do
    ClaudeCode.Services.API.query_without_streaming(%{
      messages: messages,
      system_prompt: system_prompt,
      model: model
    })
  rescue
    error -> {:error, error}
  end

  @spec extract_text_content(map()) :: String.t()
  defp extract_text_content(%{message: %{content: content}}) when is_list(content) do
    content
    |> Enum.filter(&(&1[:type] == "text"))
    |> Enum.map_join("", & &1[:text])
  end

  defp extract_text_content(%{message: %{content: content}}) when is_binary(content) do
    content
  end

  defp extract_text_content(_), do: ""

  @spec get_message_id(map()) :: String.t()
  defp get_message_id(%{message: %{id: id}}) when is_binary(id), do: id
  defp get_message_id(_), do: ""
end
