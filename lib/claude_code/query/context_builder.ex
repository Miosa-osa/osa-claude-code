defmodule ClaudeCode.Query.ContextBuilder do
  @moduledoc """
  Builds the full context payload sent to the Anthropic API on each
  iteration of the query loop.

  Responsibilities:
  - Assembling the system prompt from parts: identity, custom overrides,
    tool descriptions, project-level CLAUDE.md content, and injected memory.
  - Managing message history: trimming old messages when approaching the
    context window, applying the compact-boundary marker that tells the
    loop which messages to keep after a compaction.
  - Allocating the max_tokens budget for the current turn.
  - Returning a complete `api_request` map ready to pass to
    `ClaudeCode.Services.API.stream/2`.

  Ported from: src/utils/api.ts, src/utils/queryContext.ts,
               src/utils/attachments.ts, src/services/compact/*.ts (the
               simple parts — reactive/auto compaction lives in
               ClaudeCode.Services.Compact).
  """

  require Logger

  # ── Public API ─────────────────────────────────────────────────────────────

  @type config :: map()
  @type query_params :: map()

  @doc """
  Build the complete API request map for one query-loop iteration.

  Returns:
      %{
        model:      String.t(),
        max_tokens: pos_integer(),
        messages:   list(map()),
        system:     String.t() | list(map()),
        tools:      list(map()),
        stream:     true
      }
  """
  @spec build_request(query_params(), list(map())) :: map()
  def build_request(params, messages) do
    system_prompt = build_system_prompt_from_params(params)
    trimmed_messages = trim_messages_for_context(messages)
    api_tools = format_tools_for_api(params[:tools] || [])

    %{
      model: params.model,
      max_tokens: resolve_max_tokens(params),
      messages: normalize_messages(trimmed_messages),
      system: system_prompt,
      tools: api_tools,
      stream: true
    }
  end

  @doc """
  Build the system prompt string (or list of system blocks) from a config map.

  Used by `ClaudeCode.Query.Engine.new/1` to pre-assemble the prompt once
  per engine lifetime rather than rebuilding it on every turn.

  Order:
  1. Default identity/instruction prompt (if no custom_system_prompt given)
  2. custom_system_prompt (replaces 1 if present)
  3. Memory mechanics prompt (if CLAUDE_COWORK_MEMORY_PATH_OVERRIDE is set)
  4. append_system_prompt (always appended last)
  """
  @spec build_system_prompt(config()) :: String.t()
  def build_system_prompt(config) do
    parts = []

    # 1 / 2: default or custom base prompt
    parts =
      case config[:custom_system_prompt] do
        nil ->
          parts ++ [default_system_prompt()]

        custom when is_binary(custom) ->
          parts ++ [custom]
      end

    # 3: memory mechanics (only when memory path override is active)
    parts =
      if memory_path_override?() do
        memory_text = load_memory_prompt()

        if memory_text, do: parts ++ [memory_text], else: parts
      else
        parts
      end

    # 4: caller-supplied append
    parts =
      case config[:append_system_prompt] do
        nil -> parts
        append when is_binary(append) -> parts ++ [append]
      end

    Enum.join(parts, "\n\n")
  end

  # ── Private: request assembly ──────────────────────────────────────────────

  defp build_system_prompt_from_params(params) do
    cond do
      sp = params[:system_prompt] -> sp
      params[:config] -> build_system_prompt(params.config)
      true -> default_system_prompt()
    end
  end

  defp resolve_max_tokens(params) do
    # Honour any per-turn override (set by max_tokens recovery or caller).
    cond do
      ot = params[:max_output_tokens_override] -> ot
      mt = params[:max_tokens] -> mt
      true -> 8192
    end
  end

  # ── Private: message history management ───────────────────────────────────

  # Apply the compact boundary: only keep messages after the most recent
  # compact_boundary marker.  Mirrors getMessagesAfterCompactBoundary in
  # src/utils/messages.ts.
  defp trim_messages_for_context(messages) do
    case find_last_compact_boundary(messages) do
      nil ->
        messages

      idx ->
        Enum.drop(messages, idx)
    end
  end

  defp find_last_compact_boundary(messages) do
    messages
    |> Enum.with_index()
    |> Enum.reduce(nil, fn {msg, idx}, _acc ->
      if compact_boundary?(msg), do: idx, else: nil
    end)
    |> case do
      nil -> nil
      # idx of the boundary itself — keep from idx+1 onward.
      idx -> idx + 1
    end
  end

  defp compact_boundary?(%{type: :system, subtype: :compact_boundary}), do: true
  defp compact_boundary?(%{"type" => "system", "subtype" => "compact_boundary"}), do: true
  defp compact_boundary?(_), do: false

  # ── Private: message normalisation ────────────────────────────────────────

  # Convert internal message maps into the shape the Anthropic API expects.
  # Filters out non-API messages (attachments, system, progress, etc.).
  defp normalize_messages(messages) do
    messages
    |> Enum.filter(&api_eligible?/1)
    |> Enum.map(&normalize_message/1)
    |> merge_consecutive_same_role()
  end

  # Only user and assistant messages with valid content go to the API.
  defp api_eligible?(%{role: role}) when role in ["user", "assistant", :user, :assistant],
    do: true

  defp api_eligible?(%{"role" => role}) when role in ["user", "assistant"], do: true
  defp api_eligible?(_), do: false

  defp normalize_message(%{role: role, content: content}) do
    %{"role" => to_string(role), "content" => normalize_content(content)}
  end

  defp normalize_message(%{"role" => role, "content" => content}) do
    %{"role" => role, "content" => normalize_content(content)}
  end

  defp normalize_content(text) when is_binary(text), do: text

  defp normalize_content(blocks) when is_list(blocks) do
    Enum.map(blocks, &normalize_block/1)
  end

  defp normalize_block(%{type: :text, text: t}), do: %{"type" => "text", "text" => t}
  defp normalize_block(%{"type" => "text"} = b), do: b

  defp normalize_block(%{type: :tool_use} = b) do
    %{
      "type" => "tool_use",
      "id" => to_string(b[:id] || ""),
      "name" => b[:name] || "",
      "input" => b[:input] || %{}
    }
  end

  defp normalize_block(%{"type" => "tool_use"} = b), do: b

  defp normalize_block(%{type: :tool_result} = b) do
    %{
      "type" => "tool_result",
      "tool_use_id" => b[:tool_use_id] || "",
      "content" => normalize_content(b[:content] || ""),
      "is_error" => b[:is_error] || false
    }
  end

  defp normalize_block(%{"type" => "tool_result"} = b), do: b
  defp normalize_block(other), do: other

  # The Anthropic API requires that consecutive messages with the same role
  # are merged into one.  This can happen when tool results are collected into
  # multiple user messages.
  defp merge_consecutive_same_role([]), do: []

  defp merge_consecutive_same_role([single]), do: [single]

  defp merge_consecutive_same_role([first | rest]) do
    Enum.reduce(rest, [first], fn msg, [last | acc] ->
      if last["role"] == msg["role"] do
        merged = merge_messages(last, msg)
        [merged | acc]
      else
        [msg, last | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp merge_messages(%{"content" => c1} = base, %{"content" => c2}) do
    merged_content =
      cond do
        is_binary(c1) && is_binary(c2) -> c1 <> "\n\n" <> c2
        is_binary(c1) -> [%{"type" => "text", "text" => c1}] ++ List.wrap(c2)
        is_binary(c2) -> List.wrap(c1) ++ [%{"type" => "text", "text" => c2}]
        true -> List.wrap(c1) ++ List.wrap(c2)
      end

    %{base | "content" => merged_content}
  end

  # ── Private: tool formatting ───────────────────────────────────────────────

  # Convert internal tool definitions to the Anthropic API tool schema.
  defp format_tools_for_api(tools) do
    Enum.map(tools, fn t ->
      %{
        "name" => t[:name] || t["name"] || "",
        "description" => t[:description] || t["description"] || "",
        "input_schema" => t[:input_schema] || t["input_schema"] || %{"type" => "object", "properties" => %{}}
      }
    end)
  end

  # ── Private: system prompt helpers ────────────────────────────────────────

  defp default_system_prompt do
    """
    You are Claude Code, an AI assistant for software development.
    You have access to tools that let you read and write files, run commands,
    and interact with the user's development environment.
    Always be concise, accurate, and helpful.
    """
    |> String.trim()
  end

  defp memory_path_override? do
    System.get_env("CLAUDE_COWORK_MEMORY_PATH_OVERRIDE") != nil
  end

  # Load the memory mechanics prompt from the configured memory directory.
  # Returns nil if the file is not found or unreadable.
  defp load_memory_prompt do
    path = System.get_env("CLAUDE_COWORK_MEMORY_PATH_OVERRIDE")

    if path do
      memory_file = Path.join(path, "MEMORY.md")

      case File.read(memory_file) do
        {:ok, content} ->
          """
          ## Memory System

          You have access to a persistent memory directory at `#{path}`.
          The file `MEMORY.md` in that directory contains your long-term notes.
          Read it at the start of tasks; update it when you learn something worth
          remembering for future sessions.

          Current memory contents:

          #{content}
          """
          |> String.trim()

        {:error, _} ->
          nil
      end
    else
      nil
    end
  end
end
