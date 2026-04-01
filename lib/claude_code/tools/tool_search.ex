defmodule ClaudeCode.Tools.ToolSearch do
  @moduledoc """
  Search available tools by name or description keyword.

  Ported from: src/tools/ToolSearchTool/ToolSearchTool.ts

  `ToolSearch` acts as the discovery gateway for deferred tools — tools whose
  full schemas are not included in the initial API request to keep the context
  window small.  The model calls this tool first to find out what tools are
  available, then calls the discovered tools by name.

  ## Query syntax

  - `select:<ToolName>` — direct selection; the exact tool name or a
    comma-separated list (`select:Bash,FileRead`).
  - Any other string — keyword search over tool names, search hints, and
    descriptions.  MCP tool names use `mcp__server__action` notation and are
    parsed accordingly.

  ## Scoring (keyword search)

  | Match | Score |
  |-------|-------|
  | Exact part match (MCP) | 12 |
  | Exact part match (built-in) | 10 |
  | Partial part match (MCP) | 6 |
  | Partial part match (built-in) | 5 |
  | Full name fallback | 3 |
  | `search_hint` word-boundary match | 4 |
  | Description word-boundary match | 2 |

  Required terms (prefixed with `+`) must match; optional terms improve the score.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.ToolRegistry

  require Logger

  @default_max_results 5

  @impl ClaudeCode.Tool
  def name, do: "ToolSearch"

  @impl ClaudeCode.Tool
  def description do
    """
    Search for available tools by keyword or select them by name.

    Use "select:<ToolName>" for direct selection (supports comma-separated
    multi-select: "select:Bash,FileRead").

    Use keywords to search: "read file", "shell command", "git", "slack", etc.

    Prefix a term with + to require it: "+create +task" only returns tools that
    match both words.

    MCP tool names use the mcp__server__action format; you can search by server
    name (e.g. "slack") or action (e.g. "send message").
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "query" => %{
          "type" => "string",
          "description" =>
            "Query to find deferred tools. " <>
              "Use \"select:<tool_name>\" for direct selection, or keywords to search."
        },
        "max_results" => %{
          "type" => "integer",
          "description" => "Maximum number of results to return (default #{@default_max_results}).",
          "minimum" => 1,
          "maximum" => 20,
          "default" => @default_max_results
        }
      },
      "required" => ["query"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"query" => q}, _ctx) when is_binary(q) and q != "", do: :ok
  def validate_input(_, _), do: {:error, "query is required", 1}

  @impl ClaudeCode.Tool
  def execute(%{"query" => query} = params, _context) do
    max_results = Map.get(params, "max_results", @default_max_results)

    all_tools = ToolRegistry.list_tools()

    # "Deferred" tools in the Elixir port are all tools whose `should_defer?/0`
    # returns true.  We search this subset and fall back to the full set for
    # direct select: queries (idempotent — selecting an already-loaded tool is
    # a no-op).
    deferred_tools =
      Enum.filter(all_tools, fn
        module when is_atom(module) -> module.should_defer?()
        _mcp_map -> false
      end)

    {result_names, query_type} =
      case Regex.run(~r/^select:(.+)$/i, query, capture: :all_but_first) do
        [requested_str] ->
          requested =
            requested_str
            |> String.split(",")
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == ""))

          found = find_by_names(requested, deferred_tools, all_tools)
          {found, :select}

        nil ->
          found = keyword_search(query, deferred_tools, max_results)
          {found, :keyword}
      end

    Logger.debug(
      "[ToolSearch] #{query_type} query=#{inspect(query)} → #{length(result_names)} match(es)"
    )

    output = format_output(result_names, query, length(deferred_tools))
    {:ok, ClaudeCode.Tool.ok_result(output)}
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(_), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "discover and load deferred tools by name or keyword"

  # ── Private ───────────────────────────────────────────────────────────────────

  defp find_by_names(names, deferred, all_tools) do
    Enum.flat_map(names, fn name ->
      result =
        find_in_list(deferred, name) ||
          find_in_list(all_tools, name)

      if result, do: [tool_name(result)], else: []
    end)
    |> Enum.uniq()
  end

  defp find_in_list(tools, name) do
    Enum.find(tools, fn
      module when is_atom(module) ->
        module.name() == name or name in module.aliases()

      %{name: n} ->
        n == name
    end)
  end

  defp keyword_search(query, deferred_tools, max_results) do
    query_lower = String.downcase(String.trim(query))

    # Fast path: exact name match.
    exact =
      Enum.find(deferred_tools, fn t ->
        String.downcase(tool_name(t)) == query_lower
      end)

    if exact do
      [tool_name(exact)]
    else
      # MCP prefix shortcut.
      if String.starts_with?(query_lower, "mcp__") and String.length(query_lower) > 5 do
        prefix_matches =
          deferred_tools
          |> Enum.filter(fn t -> String.starts_with?(String.downcase(tool_name(t)), query_lower) end)
          |> Enum.take(max_results)
          |> Enum.map(&tool_name/1)

        if prefix_matches != [], do: prefix_matches, else: score_and_rank(query_lower, deferred_tools, max_results)
      else
        score_and_rank(query_lower, deferred_tools, max_results)
      end
    end
  end

  defp score_and_rank(query_lower, tools, max_results) do
    all_terms = String.split(query_lower, ~r/\s+/, trim: true)

    {required_terms, optional_terms} =
      Enum.split_with(all_terms, &String.starts_with?(&1, "+"))

    required_terms = Enum.map(required_terms, &String.slice(&1, 1..-1//1))
    scoring_terms = if required_terms != [], do: required_terms ++ optional_terms, else: all_terms

    tools
    |> Enum.filter(fn t ->
      if required_terms == [] do
        true
      else
        Enum.all?(required_terms, fn term ->
          tool_matches_term(t, term)
        end)
      end
    end)
    |> Enum.map(fn t -> {tool_name(t), score_tool(t, scoring_terms)} end)
    |> Enum.filter(fn {_, score} -> score > 0 end)
    |> Enum.sort_by(fn {_, score} -> score end, :desc)
    |> Enum.take(max_results)
    |> Enum.map(fn {name, _} -> name end)
  end

  defp score_tool(tool, terms) do
    name = tool_name(tool)
    hint = tool_search_hint(tool) || ""
    parsed = parse_tool_name(name)

    Enum.reduce(terms, 0, fn term, acc ->
      pattern = ~r/\b#{Regex.escape(term)}\b/

      part_score =
        cond do
          term in parsed.parts ->
            if parsed.is_mcp, do: 12, else: 10

          Enum.any?(parsed.parts, &String.contains?(&1, term)) ->
            if parsed.is_mcp, do: 6, else: 5

          String.contains?(parsed.full, term) ->
            3

          true ->
            0
        end

      hint_score =
        if hint != "" and Regex.match?(pattern, String.downcase(hint)), do: 4, else: 0

      acc + part_score + hint_score
    end)
  end

  defp tool_matches_term(tool, term) do
    name = tool_name(tool)
    hint = tool_search_hint(tool) || ""
    parsed = parse_tool_name(name)
    pattern = ~r/\b#{Regex.escape(term)}\b/

    term in parsed.parts or
      Enum.any?(parsed.parts, &String.contains?(&1, term)) or
      Regex.match?(pattern, String.downcase(hint))
  end

  defp parse_tool_name(name) do
    if String.starts_with?(name, "mcp__") do
      without_prefix = String.replace_prefix(name, "mcp__", "") |> String.downcase()
      parts = String.split(without_prefix, "__") |> Enum.flat_map(&String.split(&1, "_"))
      %{parts: Enum.filter(parts, &(&1 != "")), full: String.replace(without_prefix, ~r/__+/, " "), is_mcp: true}
    else
      parts =
        name
        |> String.replace(~r/([a-z])([A-Z])/, "\\1 \\2")
        |> String.replace("_", " ")
        |> String.downcase()
        |> String.split(~r/\s+/, trim: true)

      %{parts: parts, full: Enum.join(parts, " "), is_mcp: false}
    end
  end

  defp tool_name(module) when is_atom(module), do: module.name()
  defp tool_name(%{name: name}), do: name

  defp tool_search_hint(module) when is_atom(module), do: module.search_hint()
  defp tool_search_hint(%{search_hint: hint}), do: hint
  defp tool_search_hint(_), do: nil

  defp format_output([], query, total_deferred) do
    "No matching tools found for \"#{query}\". " <>
      "#{total_deferred} deferred tool(s) available. Try different keywords."
  end

  defp format_output(names, query, _total_deferred) do
    header = "Found #{length(names)} tool(s) matching \"#{query}\":"
    items = Enum.map(names, fn n -> "  - #{n}" end)
    Enum.join([header | items], "\n")
  end
end
