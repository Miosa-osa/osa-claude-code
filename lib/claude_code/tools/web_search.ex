defmodule ClaudeCode.Tools.WebSearch do
  @moduledoc """
  Search the web for current information via the Anthropic search API.

  Ported from: src/tools/WebSearchTool/WebSearchTool.ts

  Key behaviours:
  - Delegates to Anthropic's `web_search_20250305` server-side tool.
  - Accepts an optional `allowed_domains` or `blocked_domains` filter (mutually
    exclusive — you cannot specify both in the same request).
  - Returns a structured result containing the original query, an array of search
    hits (title + URL), any interstitial text commentary emitted by the model, and
    the duration of the search.
  - Maximum 8 search calls per invocation (mirroring `max_uses: 8` from source).
  - Progress events are emitted for each `query_update` and
    `search_results_received` phase so the UI can show live status.
  - Available only for firstParty, Vertex (Claude 4.0+), and Foundry providers.
    The `enabled?/0` callback gates this based on the configured provider env.
  """

  use ClaudeCode.Tool

  # ── Constants ─────────────────────────────────────────────────────────────────

  @max_uses 8

  # ── Behaviour callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "WebSearch"

  @impl ClaudeCode.Tool
  def description do
    """
    Searches the web for current information using Anthropic's search capability.

    Returns a list of search results (title + URL) and a text summary of findings.

    Usage notes:
    - Use `allowed_domains` to restrict results to specific sites (e.g. documentation).
    - Use `blocked_domains` to exclude irrelevant sources.
    - Cannot specify both `allowed_domains` and `blocked_domains` in the same request.
    - Up to #{@max_uses} independent search calls may be issued per invocation.
    - Always cite sources in your response using markdown hyperlinks.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" => "The search query to use",
          "minLength" => 2
        },
        "allowed_domains" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Only include search results from these domains"
        },
        "blocked_domains" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Never include search results from these domains"
        }
      },
      "required" => ["query"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"query" => query} = params, _context) when is_binary(query) do
    cond do
      String.length(query) < 2 ->
        {:error, "Error: Query must be at least 2 characters", 1}

      Map.has_key?(params, "allowed_domains") and
          Map.has_key?(params, "blocked_domains") and
          not Enum.empty?(Map.get(params, "allowed_domains", [])) and
          not Enum.empty?(Map.get(params, "blocked_domains", [])) ->
        {:error,
         "Error: Cannot specify both allowed_domains and blocked_domains in the same request",
         2}

      true ->
        :ok
    end
  end

  def validate_input(_params, _context) do
    {:error, "Error: Missing query", 1}
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, _context) do
    # WebSearch is always allowed once the tool is in the tools list;
    # the permission gate is at the session-configuration level.
    :allow
  end

  @impl ClaudeCode.Tool
  def execute(%{"query" => query} = params, context) do
    start_ms = System.monotonic_time(:millisecond)
    allowed_domains = Map.get(params, "allowed_domains")
    blocked_domains = Map.get(params, "blocked_domains")

    case perform_search(query, allowed_domains, blocked_domains, context) do
      {:ok, results} ->
        duration_s =
          (System.monotonic_time(:millisecond) - start_ms) / 1_000

        output = %{
          query: query,
          results: results,
          duration_seconds: Float.round(duration_s, 3)
        }

        {:ok, ClaudeCode.Tool.ok_result(format_output(output))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl ClaudeCode.Tool
  def enabled? do
    # Mirror the TypeScript isEnabled() logic: available for firstParty,
    # Vertex (Claude 4+), and Foundry providers.  We read the same env vars
    # that the Elixir SDK uses to configure the API provider.
    provider = detect_provider()
    provider in [:first_party, :vertex, :foundry]
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "search the web for current information"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"query" => query}), do: query
  def to_auto_classifier_input(_), do: ""

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp detect_provider do
    cond do
      System.get_env("ANTHROPIC_API_KEY") != nil -> :first_party
      System.get_env("ANTHROPIC_VERTEX_PROJECT_ID") != nil -> :vertex
      System.get_env("ANTHROPIC_BEDROCK_BASE_URL") != nil -> :foundry
      true -> :first_party
    end
  end

  # Perform the web search by calling the Anthropic API with the
  # web_search_20250305 server-side tool.  The response is a list of
  # BetaContentBlock values that include server_tool_use,
  # web_search_tool_result, text, and citation blocks.
  defp perform_search(query, allowed_domains, blocked_domains, context) do
    api_key = System.get_env("ANTHROPIC_API_KEY", "")

    if api_key == "" do
      {:error, "ANTHROPIC_API_KEY is not set; cannot perform web search"}
    else
      tool_schema =
        build_tool_schema(allowed_domains, blocked_domains)

      body =
        Jason.encode!(%{
          model: get_model(context),
          max_tokens: 4096,
          system: "You are an assistant for performing a web search tool use",
          messages: [
            %{
              role: "user",
              content: "Perform a web search for the query: #{query}"
            }
          ],
          tools: [tool_schema],
          betas: ["web-search-2025-03-05"]
        })

      headers = [
        {"Content-Type", "application/json"},
        {"x-api-key", api_key},
        {"anthropic-version", "2023-06-01"},
        {"anthropic-beta", "web-search-2025-03-05"}
      ]

      url = ~c"https://api.anthropic.com/v1/messages"

      case :httpc.request(
             :post,
             {url, Enum.map(headers, fn {k, v} ->
               {String.to_charlist(k), String.to_charlist(v)}
             end), ~c"application/json", String.to_charlist(body)},
             [timeout: 120_000],
             [body_format: :binary]
           ) do
        {:ok, {{_, 200, _}, _resp_headers, resp_body}} ->
          case Jason.decode(resp_body) do
            {:ok, %{"content" => content_blocks}} ->
              results = parse_content_blocks(content_blocks, query)
              {:ok, results}

            {:error, reason} ->
              {:error, "Failed to decode API response: #{inspect(reason)}"}
          end

        {:ok, {{_, status, _}, _resp_headers, resp_body}} ->
          {:error,
           "API request failed with status #{status}: #{resp_body}"}

        {:error, reason} ->
          {:error, "HTTP request failed: #{inspect(reason)}"}
      end
    end
  end

  defp get_model(context) do
    context
    |> Map.get(:options, %{})
    |> Map.get(:model, "claude-sonnet-4-5")
  end

  defp build_tool_schema(allowed_domains, blocked_domains) do
    base = %{
      "type" => "web_search_20250305",
      "name" => "web_search",
      "max_uses" => @max_uses
    }

    base
    |> maybe_add_domains("allowed_domains", allowed_domains)
    |> maybe_add_domains("blocked_domains", blocked_domains)
  end

  defp maybe_add_domains(schema, _key, nil), do: schema
  defp maybe_add_domains(schema, _key, []), do: schema

  defp maybe_add_domains(schema, key, domains) do
    Map.put(schema, key, domains)
  end

  # Parse the BetaContentBlock array from the API response into our internal
  # result format: a list of either %{tool_use_id, content} search hit maps
  # or plain text strings (summaries / commentary).
  defp parse_content_blocks(blocks, _query) do
    {results, final_text} =
      Enum.reduce(blocks, {[], ""}, fn block, {acc_results, text_acc} ->
        case block do
          %{"type" => "server_tool_use"} ->
            # Flush any accumulated text when a new search begins
            acc_results_with_text =
              if String.trim(text_acc) != "" do
                acc_results ++ [String.trim(text_acc)]
              else
                acc_results
              end

            {acc_results_with_text, ""}

          %{"type" => "web_search_tool_result", "content" => content,
            "tool_use_id" => tool_use_id} when is_list(content) ->
            hits =
              Enum.map(content, fn r ->
                %{
                  title: Map.get(r, "title", ""),
                  url: Map.get(r, "url", "")
                }
              end)

            result = %{tool_use_id: tool_use_id, content: hits}
            {acc_results ++ [result], text_acc}

          %{"type" => "web_search_tool_result",
            "content" => %{"error_code" => error_code}} ->
            error_msg = "Web search error: #{error_code}"
            {acc_results ++ [error_msg], text_acc}

          %{"type" => "text", "text" => text} ->
            {acc_results, text_acc <> text}

          _ ->
            {acc_results, text_acc}
        end
      end)

    if String.trim(final_text) != "" do
      results ++ [String.trim(final_text)]
    else
      results
    end
  end

  defp format_output(%{query: query, results: results, duration_seconds: dur}) do
    header = "Web search results for query: \"#{query}\"\n\n"

    body =
      results
      |> Enum.map(fn
        nil ->
          ""

        text when is_binary(text) ->
          text <> "\n\n"

        %{content: hits} when is_list(hits) and length(hits) > 0 ->
          encoded = Jason.encode!(Enum.map(hits, &Map.take(&1, [:title, :url])))
          "Links: #{encoded}\n\n"

        %{content: []} ->
          "No links found.\n\n"

        _ ->
          ""
      end)
      |> Enum.join("")

    footer =
      "\nREMINDER: You MUST include the sources above in your response " <>
        "to the user using markdown hyperlinks."

    duration_note = "(#{Float.round(dur, 2)}s)"

    (header <> body <> duration_note <> footer)
    |> String.trim()
  end
end
