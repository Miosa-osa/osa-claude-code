defmodule ClaudeCode.Utils.Telemetry.BetaSessionTracing do
  @moduledoc """
  Beta session tracing for ClaudeCode.

  Ported from: src/utils/telemetry/betaSessionTracing.ts

  Enables detailed tracing when `ENABLE_BETA_TRACING_DETAILED=1` and
  `BETA_TRACING_ENDPOINT` are set.

  ## Visibility rules

  | Content        | External | Ant |
  |----------------|----------|-----|
  | System prompts | yes      | yes |
  | Model output   | yes      | yes |
  | Thinking output| no       | yes |
  | Tools          | yes      | yes |
  | new_context    | yes      | yes |

  ## Key features

  - Per-agent message tracking with hash-based deduplication (avoids sending
    full conversation history on every request)
  - System prompt logging once per unique hash
  - Detailed `new_context` attributes for LLM request spans
  - Tool input / result attribute helpers
  """

  alias ClaudeCode.Utils.Telemetry.Events

  # 60 KB — mirrors Honeycomb's 64 KB attribute limit with a safety margin
  @max_content_size 60 * 1024

  # Fixed salt used to derive plugin_id_hash values
  @plugin_id_hash_salt "claude-plugin-telemetry-v1"

  # ── Beta tracing gate ──────────────────────────────────────────────────

  @doc """
  Return `true` when beta detailed tracing is fully enabled.

  Requires both `ENABLE_BETA_TRACING_DETAILED=1` and a non-empty
  `BETA_TRACING_ENDPOINT`.  For non-ant users the session must also be
  non-interactive OR the feature gate (`tengu_trace_lantern`) must be
  active.
  """
  @spec beta_tracing_enabled?() :: boolean()
  def beta_tracing_enabled? do
    base =
      System.get_env("ENABLE_BETA_TRACING_DETAILED") in ["1", "true", "yes"] and
        not is_nil(System.get_env("BETA_TRACING_ENDPOINT"))

    if not base do
      false
    else
      if System.get_env("USER_TYPE") == "ant" do
        true
      else
        # For external users: non-interactive session OR feature-gated
        non_interactive_session?()
      end
    end
  end

  # ── Content helpers ────────────────────────────────────────────────────

  @doc """
  Truncate `content` to at most `max_size` bytes (default `@max_content_size`).

  Returns `{truncated_content, was_truncated?}`.
  """
  @spec truncate_content(String.t(), pos_integer()) :: {String.t(), boolean()}
  def truncate_content(content, max_size \\ @max_content_size) do
    if byte_size(content) <= max_size do
      {content, false}
    else
      truncated = binary_part(content, 0, max_size) <> "\n\n[TRUNCATED - Content exceeds 60KB limit]"
      {truncated, true}
    end
  end

  @doc """
  Clear all beta tracing state (called after context compaction).
  """
  @spec clear_state() :: :ok
  def clear_state do
    Agent.update(__MODULE__.State, fn _ ->
      %{seen_hashes: MapSet.new(), last_reported_message_hash: %{}}
    end)
  end

  # ── Beta attribute helpers ─────────────────────────────────────────────

  @doc """
  Add beta attributes to an interaction span.  Records `new_context` with
  the (potentially redacted) user prompt.
  """
  @spec add_beta_interaction_attributes(String.t(), String.t()) :: :ok
  def add_beta_interaction_attributes(_span_id, user_prompt) do
    unless beta_tracing_enabled?(), do: :ok

    raw = "[USER PROMPT]\n#{user_prompt}"
    {truncated, was_truncated} = truncate_content(raw)

    attrs = %{"new_context" => truncated}

    attrs =
      if was_truncated do
        Map.merge(attrs, %{
          "new_context_truncated" => true,
          "new_context_original_length" => String.length(user_prompt)
        })
      else
        attrs
      end

    emit_span_attrs(attrs)
  end

  @doc """
  Add beta attributes to an LLM request span.

  Handles system prompt logging (once per unique hash), tool schema logging
  (once per tool hash), and `new_context` delta computation.
  """
  @spec add_beta_llm_request_attributes(String.t(), map() | nil, list() | nil) :: :ok
  def add_beta_llm_request_attributes(_span_id, new_context, messages_for_api) do
    unless beta_tracing_enabled?(), do: :ok

    attrs = %{}

    attrs =
      if new_context[:system_prompt] do
        sp = new_context[:system_prompt]
        hash = hash_system_prompt(sp)
        preview = String.slice(sp, 0, 500)

        sp_attrs = %{
          "system_prompt_hash" => hash,
          "system_prompt_preview" => preview,
          "system_prompt_length" => String.length(sp)
        }

        # Log full system prompt only once per unique hash per session
        unless seen_hash?(hash) do
          mark_seen(hash)
          {truncated_sp, was_truncated} = truncate_content(sp)

          meta =
            %{
              "system_prompt_hash" => hash,
              "system_prompt" => truncated_sp,
              "system_prompt_length" => "#{String.length(sp)}"
            }
            |> maybe_add_truncation_flag(was_truncated, "system_prompt_truncated")

          Events.log_otel_event("system_prompt", meta)
        end

        Map.merge(attrs, sp_attrs)
      else
        attrs
      end

    attrs =
      if new_context[:tools] do
        case Jason.decode(new_context[:tools]) do
          {:ok, tools_array} when is_list(tools_array) ->
            tools_with_hashes =
              Enum.map(tools_array, fn tool ->
                tool_json = Jason.encode!(tool)
                tool_hash = short_hash(tool_json)
                name = Map.get(tool, "name", "unknown")
                %{name: name, hash: tool_hash, json: tool_json}
              end)

            tool_hash_pairs = Enum.map(tools_with_hashes, &%{name: &1.name, hash: &1.hash})

            # Log each tool's full schema once per unique hash
            Enum.each(tools_with_hashes, fn %{name: name, hash: hash, json: json} ->
              tool_key = "tool_#{hash}"

              unless seen_hash?(tool_key) do
                mark_seen(tool_key)
                {truncated_tool, was_truncated} = truncate_content(json)

                meta =
                  %{
                    "tool_name" => name,
                    "tool_hash" => hash,
                    "tool" => truncated_tool
                  }
                  |> maybe_add_truncation_flag(was_truncated, "tool_truncated")

                Events.log_otel_event("tool", meta)
              end
            end)

            Map.merge(attrs, %{
              "tools" => Jason.encode!(tool_hash_pairs),
              "tools_count" => length(tools_with_hashes)
            })

          _ ->
            Map.put(attrs, "tools_parse_error", true)
        end
      else
        attrs
      end

    # Compute new_context delta
    attrs =
      if messages_for_api && length(messages_for_api) > 0 && new_context[:query_source] do
        query_source = new_context[:query_source]
        last_hash = get_last_reported_hash(query_source)

        start_index =
          if last_hash do
            messages_for_api
            |> Enum.with_index()
            |> Enum.find_value(0, fn {msg, idx} ->
              if hash_message(msg) == last_hash, do: idx + 1, else: nil
            end)
          else
            0
          end

        new_messages =
          messages_for_api
          |> Enum.drop(start_index)
          |> Enum.filter(&(&1[:type] == "user"))

        if length(new_messages) > 0 do
          {context_parts, system_reminders} = format_messages_for_context(new_messages)

          attrs =
            if length(context_parts) > 0 do
              full_ctx = Enum.join(context_parts, "\n\n---\n\n")
              {truncated_ctx, was_truncated} = truncate_content(full_ctx)

              ctx_attrs = %{
                "new_context" => truncated_ctx,
                "new_context_message_count" => length(new_messages)
              }

              ctx_attrs =
                if was_truncated do
                  Map.merge(ctx_attrs, %{
                    "new_context_truncated" => true,
                    "new_context_original_length" => String.length(full_ctx)
                  })
                else
                  ctx_attrs
                end

              Map.merge(attrs, ctx_attrs)
            else
              attrs
            end

          attrs =
            if length(system_reminders) > 0 do
              full_reminders = Enum.join(system_reminders, "\n\n---\n\n")
              {truncated_rem, was_truncated} = truncate_content(full_reminders)

              rem_attrs = %{
                "system_reminders" => truncated_rem,
                "system_reminders_count" => length(system_reminders)
              }

              rem_attrs =
                if was_truncated do
                  Map.merge(rem_attrs, %{
                    "system_reminders_truncated" => true,
                    "system_reminders_original_length" => String.length(full_reminders)
                  })
                else
                  rem_attrs
                end

              Map.merge(attrs, rem_attrs)
            else
              attrs
            end

          # Update last-reported hash
          last_msg = List.last(messages_for_api)
          if last_msg, do: set_last_reported_hash(query_source, hash_message(last_msg))

          attrs
        else
          attrs
        end
      else
        attrs
      end

    emit_span_attrs(attrs)
  end

  @doc """
  Add beta attributes to `end_llm_request_span` — model output and (ant-only)
  thinking output.
  """
  @spec add_beta_llm_response_attributes(map(), map() | nil) :: map()
  def add_beta_llm_response_attributes(end_attrs, metadata) do
    unless beta_tracing_enabled?() or is_nil(metadata) do
      end_attrs
    end

    end_attrs =
      if metadata[:model_output] do
        {model_output, was_truncated} = truncate_content(metadata[:model_output])

        end_attrs = Map.put(end_attrs, "response.model_output", model_output)

        if was_truncated do
          Map.merge(end_attrs, %{
            "response.model_output_truncated" => true,
            "response.model_output_original_length" => String.length(metadata[:model_output])
          })
        else
          end_attrs
        end
      else
        end_attrs
      end

    # Thinking output is ant-only
    if System.get_env("USER_TYPE") == "ant" and metadata[:thinking_output] do
      {thinking_output, was_truncated} = truncate_content(metadata[:thinking_output])

      end_attrs = Map.put(end_attrs, "response.thinking_output", thinking_output)

      if was_truncated do
        Map.merge(end_attrs, %{
          "response.thinking_output_truncated" => true,
          "response.thinking_output_original_length" => String.length(metadata[:thinking_output])
        })
      else
        end_attrs
      end
    else
      end_attrs
    end
  end

  @doc """
  Add beta tool-input attributes to a tool span.
  """
  @spec add_beta_tool_input_attributes(String.t(), String.t(), String.t()) :: :ok
  def add_beta_tool_input_attributes(_span_id, tool_name, tool_input) do
    unless beta_tracing_enabled?(), do: :ok

    raw = "[TOOL INPUT: #{tool_name}]\n#{tool_input}"
    {truncated, was_truncated} = truncate_content(raw)

    attrs = %{"tool_input" => truncated}

    attrs =
      if was_truncated do
        Map.merge(attrs, %{
          "tool_input_truncated" => true,
          "tool_input_original_length" => String.length(tool_input)
        })
      else
        attrs
      end

    emit_span_attrs(attrs)
  end

  @doc """
  Add beta tool-result attributes to the `end_tool_span` attributes map.
  """
  @spec add_beta_tool_result_attributes(map(), term(), String.t()) :: map()
  def add_beta_tool_result_attributes(end_attrs, tool_name, tool_result) do
    unless beta_tracing_enabled?() do
      end_attrs
    else
      raw = "[TOOL RESULT: #{tool_name}]\n#{tool_result}"
      {truncated, was_truncated} = truncate_content(raw)

      end_attrs = Map.put(end_attrs, "new_context", truncated)

      if was_truncated do
        Map.merge(end_attrs, %{
          "new_context_truncated" => true,
          "new_context_original_length" => String.length(tool_result)
        })
      else
        end_attrs
      end
    end
  end

  @doc """
  Compute an opaque per-plugin aggregation hash (16 hex chars).
  Mirrors `hashPluginId` from `pluginTelemetry.ts`.
  """
  @spec hash_plugin_id(String.t(), String.t() | nil) :: String.t()
  def hash_plugin_id(name, marketplace \\ nil) do
    key = if marketplace, do: "#{name}@#{String.downcase(marketplace)}", else: name
    :crypto.hash(:sha256, key <> @plugin_id_hash_salt) |> Base.encode16(case: :lower) |> String.slice(0, 16)
  end

  # ── Private helpers ────────────────────────────────────────────────────

  @spec non_interactive_session?() :: boolean()
  defp non_interactive_session? do
    # Non-interactive when stdin is not a tty
    not :io.columns() |> elem(0) == :ok
  end

  @spec short_hash(String.t()) :: String.t()
  defp short_hash(content) do
    :crypto.hash(:sha256, content) |> Base.encode16(case: :lower) |> String.slice(0, 12)
  end

  @spec hash_system_prompt(String.t()) :: String.t()
  defp hash_system_prompt(sp), do: "sp_#{short_hash(sp)}"

  @spec hash_message(map()) :: String.t()
  defp hash_message(message) do
    content = Jason.encode!(message[:message][:content] || message["message"]["content"] || "")
    "msg_#{short_hash(content)}"
  end

  @system_reminder_re ~r/^<system-reminder>\n?([\s\S]*?)\n?<\/system-reminder>$/

  @spec extract_system_reminder_content(String.t()) :: String.t() | nil
  defp extract_system_reminder_content(text) do
    case Regex.run(@system_reminder_re, String.trim(text), capture: :all_but_first) do
      [inner] when inner != "" -> String.trim(inner)
      _ -> nil
    end
  end

  @spec format_messages_for_context(list()) :: {list(), list()}
  defp format_messages_for_context(messages) do
    Enum.reduce(messages, {[], []}, fn message, {context_parts, system_reminders} ->
      content = message[:message][:content] || message["message"]["content"]

      case content do
        text when is_binary(text) ->
          case extract_system_reminder_content(text) do
            nil -> {context_parts ++ ["[USER]\n#{text}"], system_reminders}
            reminder -> {context_parts, system_reminders ++ [reminder]}
          end

        blocks when is_list(blocks) ->
          Enum.reduce(blocks, {context_parts, system_reminders}, fn block, {cp, sr} ->
            block_type = block[:type] || block["type"]

            case block_type do
              "text" ->
                text = block[:text] || block["text"] || ""

                case extract_system_reminder_content(text) do
                  nil -> {cp ++ ["[USER]\n#{text}"], sr}
                  reminder -> {cp, sr ++ [reminder]}
                end

              "tool_result" ->
                result_content = block[:content] || block["content"] || ""
                result_text = if is_binary(result_content), do: result_content, else: Jason.encode!(result_content)
                tool_use_id = block[:tool_use_id] || block["tool_use_id"] || ""

                case extract_system_reminder_content(result_text) do
                  nil -> {cp ++ ["[TOOL RESULT: #{tool_use_id}]\n#{result_text}"], sr}
                  reminder -> {cp, sr ++ [reminder]}
                end

              _ ->
                {cp, sr}
            end
          end)

        _ ->
          {context_parts, system_reminders}
      end
    end)
  end

  # ── Hash tracking (session-level ETS) ─────────────────────────────────

  @ets_table :claude_code_beta_tracing_state

  defp ensure_ets do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])
        :ets.insert(@ets_table, {:seen_hashes, MapSet.new()})
        :ets.insert(@ets_table, {:last_reported, %{}})

      _ ->
        :ok
    end
  end

  @spec seen_hash?(String.t()) :: boolean()
  defp seen_hash?(hash) do
    ensure_ets()

    case :ets.lookup(@ets_table, :seen_hashes) do
      [{:seen_hashes, set}] -> MapSet.member?(set, hash)
      _ -> false
    end
  end

  @spec mark_seen(String.t()) :: :ok
  defp mark_seen(hash) do
    ensure_ets()

    current =
      case :ets.lookup(@ets_table, :seen_hashes) do
        [{:seen_hashes, set}] -> set
        _ -> MapSet.new()
      end

    :ets.insert(@ets_table, {:seen_hashes, MapSet.put(current, hash)})
    :ok
  end

  @spec get_last_reported_hash(String.t()) :: String.t() | nil
  defp get_last_reported_hash(query_source) do
    ensure_ets()

    case :ets.lookup(@ets_table, :last_reported) do
      [{:last_reported, map}] -> Map.get(map, query_source)
      _ -> nil
    end
  end

  @spec set_last_reported_hash(String.t(), String.t()) :: :ok
  defp set_last_reported_hash(query_source, hash) do
    ensure_ets()

    current =
      case :ets.lookup(@ets_table, :last_reported) do
        [{:last_reported, map}] -> map
        _ -> %{}
      end

    :ets.insert(@ets_table, {:last_reported, Map.put(current, query_source, hash)})
    :ok
  end

  # ── Stub span attribute emission ──────────────────────────────────────

  # In a full OTel integration these would be added to the active span.
  # Here we emit them as a discrete telemetry event so observability
  # handlers can still consume them.
  @spec emit_span_attrs(map()) :: :ok
  defp emit_span_attrs(attrs) when map_size(attrs) == 0, do: :ok

  defp emit_span_attrs(attrs) do
    :telemetry.execute(
      [:claude_code, :span, :attrs],
      %{count: map_size(attrs)},
      attrs
    )

    :ok
  end

  @spec maybe_add_truncation_flag(map(), boolean(), String.t()) :: map()
  defp maybe_add_truncation_flag(attrs, false, _key), do: attrs
  defp maybe_add_truncation_flag(attrs, true, key), do: Map.put(attrs, key, "true")
end
