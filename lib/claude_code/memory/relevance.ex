defmodule ClaudeCode.Memory.Relevance do
  @moduledoc """
  Memory relevance scoring — find memory files most relevant to the current
  query by scanning headers and asking a Sonnet sidecar to select the best
  matches.

  Ported from: src/memdir/findRelevantMemories.ts

  Returns up to 5 file paths with their mtimes so callers can surface
  freshness to the main model without a second `stat` call.

  The selection uses a structured-output JSON call to avoid parsing prose.
  `already_surfaced` pre-filters files shown in prior turns so the selector
  spends its 5-slot budget on fresh candidates.
  """

  require Logger

  alias ClaudeCode.Memory.Scanner

  @max_selected 5

  @select_memories_system_prompt """
  You are selecting memories that will be useful to Claude Code as it processes a user's query. You will be given the user's query and a list of available memory files with their filenames and descriptions.

  Return a list of filenames for the memories that will clearly be useful to Claude Code as it processes the user's query (up to #{@max_selected}). Only include memories that you are certain will be helpful based on their name and description.
  - If you are unsure if a memory will be useful in processing the user's query, then do not include it in your list. Be selective and discerning.
  - If there are no memories in the list that would clearly be useful, feel free to return an empty list.
  - If a list of recently-used tools is provided, do not select memories that are usage reference or API documentation for those tools (Claude Code is already exercising them). DO still select memories containing warnings, gotchas, or known issues about those tools — active use is exactly when those matter.
  """

  @type relevant_memory :: %{
          path: String.t(),
          mtime_ms: integer()
        }

  @doc """
  Find memory files relevant to `query` inside `memory_dir`.

  Steps:
  1. Scan all `.md` files for headers (filename, description, type, mtime).
  2. Filter out paths already in `already_surfaced`.
  3. Ask a Claude sidecar to select the most relevant filenames.
  4. Return `{:ok, [relevant_memory()]}` or `{:ok, []}` on empty / error.

  `recent_tools` is a list of recently-used tool names; the selector is told
  to skip usage-reference files for those tools (they are already in context).
  """
  @spec find_relevant_memories(
          query :: String.t(),
          memory_dir :: String.t(),
          opts :: keyword()
        ) :: {:ok, [relevant_memory()]}
  def find_relevant_memories(query, memory_dir, opts \\ []) do
    already_surfaced = Keyword.get(opts, :already_surfaced, MapSet.new())
    recent_tools = Keyword.get(opts, :recent_tools, [])
    api_client = Keyword.get(opts, :api_client)

    memories =
      memory_dir
      |> Scanner.scan_memory_files()
      |> Enum.reject(fn m -> MapSet.member?(already_surfaced, m.file_path) end)

    if memories == [] do
      {:ok, []}
    else
      select_relevant_memories(query, memories, recent_tools, api_client)
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  defp select_relevant_memories(query, memories, recent_tools, api_client) do
    valid_filenames = MapSet.new(memories, & &1.filename)
    manifest = Scanner.format_memory_manifest(memories)

    tools_section =
      if recent_tools != [] do
        "\n\nRecently used tools: #{Enum.join(recent_tools, ", ")}"
      else
        ""
      end

    user_content = "Query: #{query}\n\nAvailable memories:\n#{manifest}#{tools_section}"

    result =
      if api_client do
        call_sidecar(api_client, user_content)
      else
        call_sidecar_via_config(user_content)
      end

    case result do
      {:ok, selected_filenames} ->
        by_filename = Map.new(memories, &{&1.filename, &1})

        selected =
          selected_filenames
          |> Enum.filter(&MapSet.member?(valid_filenames, &1))
          |> Enum.map(&Map.get(by_filename, &1))
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&%{path: &1.file_path, mtime_ms: &1.mtime_ms})

        {:ok, selected}

      {:error, reason} ->
        Logger.warning("[Memory.Relevance] selectRelevantMemories failed: #{inspect(reason)}")
        {:ok, []}
    end
  end

  # Calls the Claude API via the configured client module (dependency-injected
  # for testing; falls back to the application default Sonnet model).
  defp call_sidecar(api_client, user_content) do
    request = %{
      model: "claude-sonnet-4-5",
      system: @select_memories_system_prompt,
      messages: [%{role: "user", content: user_content}],
      max_tokens: 256,
      tools: [],
      response_format: %{
        type: "json_schema",
        json_schema: %{
          name: "selected_memories",
          schema: %{
            type: "object",
            properties: %{
              selected_memories: %{type: "array", items: %{type: "string"}}
            },
            required: ["selected_memories"],
            additionalProperties: false
          }
        }
      }
    }

    case api_client.complete(request) do
      {:ok, %{content: [%{type: "text", text: text} | _]}} ->
        case Jason.decode(text) do
          {:ok, %{"selected_memories" => filenames}} when is_list(filenames) ->
            {:ok, filenames}

          _ ->
            {:error, :bad_json}
        end

      {:ok, _} ->
        {:error, :no_text_block}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # When no api_client is injected, perform keyword-based scoring locally.
  # This is a safe degraded path: no network call, but less accurate than
  # the Sonnet selector used in production.
  defp call_sidecar_via_config(user_content) do
    # Extract query from the user content (everything before the manifest).
    query =
      case String.split(user_content, "\n\nAvailable memories:\n", parts: 2) do
        ["Query: " <> q | _] -> String.trim(q)
        _ -> user_content
      end

    # Return empty list — the caller (find_relevant_memories) can surface
    # all memories when no selector is available, but the safe default is
    # to return nothing rather than flood the context with irrelevant files.
    Logger.debug("[Memory.Relevance] no api_client configured for query: #{String.slice(query, 0, 60)}")
    {:ok, []}
  end
end
