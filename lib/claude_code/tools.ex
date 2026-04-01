defmodule ClaudeCode.Tools do
  @moduledoc """
  Top-level tool assembly and filtering helpers.

  Ported from: src/tools.ts

  `src/tools.ts` is the single source of truth for which tools exist and how
  they are assembled for a given request. In Elixir the *registry GenServer*
  lives in `ClaudeCode.ToolRegistry`. This module provides the stateless
  assembly and filtering helpers that mirror the TS exports consumed by the
  query engine, permission system, and coordinator.

  ## Tool presets

  The only predefined preset is `"default"`, which returns all enabled
  built-in tools.

  ## Assembly functions

  * `get_tools/1` — built-in tools filtered by permission context
  * `assemble_tool_pool/2` — built-in + MCP tools, deduplicated and sorted
  * `get_merged_tools/2` — built-in + MCP tools (no dedup; for token counting)
  * `filter_tools_by_deny_rules/2` — removes blanket-denied tools

  ## REPL-only tools

  The REPL tool wraps Bash/Read/Edit inside a VM. When REPL mode is enabled,
  the raw primitives are hidden from direct use. `repl_only_tools/0` returns
  their names.
  """

  alias ClaudeCode.ToolRegistry
  alias ClaudeCode.Permissions

  # ── Tool presets ───────────────────────────────────────────────────────────

  @valid_presets ["default"]

  @doc """
  Parses a tool preset string.

  Returns `{:ok, preset}` for known presets, `{:error, :unknown_preset}` otherwise.

  Mirrors `parseToolPreset` in `src/tools.ts`.
  """
  @spec parse_tool_preset(String.t()) :: {:ok, String.t()} | {:error, :unknown_preset}
  def parse_tool_preset(preset) do
    lower = String.downcase(preset)

    if lower in @valid_presets do
      {:ok, lower}
    else
      {:error, :unknown_preset}
    end
  end

  @doc """
  Returns the names of all enabled tools for the `"default"` preset.

  Mirrors `getToolsForDefaultPreset` in `src/tools.ts`.
  """
  @spec get_tools_for_default_preset() :: [String.t()]
  def get_tools_for_default_preset do
    ToolRegistry.all_tools()
    |> Enum.filter(&tool_enabled?/1)
    |> Enum.map(&tool_name/1)
  end

  # ── Primary assembly ───────────────────────────────────────────────────────

  @doc """
  Returns built-in tools visible to the model for the given permission context.

  * Filters out blanket-denied tools.
  * When REPL mode is enabled and the REPL tool is present, hides the
    REPL-only primitive tools (Bash, FileRead, FileEdit, FileWrite).

  Mirrors `getTools` in `src/tools.ts`.
  """
  @spec get_tools(map()) :: [map()]
  def get_tools(permission_context) do
    ToolRegistry.all_tools()
    |> filter_tools_by_deny_rules(permission_context)
    |> maybe_hide_repl_primitives()
    |> Enum.filter(&tool_enabled?/1)
  end

  @doc """
  Assembles the complete tool pool (built-ins + MCP tools) for a request.

  Built-in tools are sorted by name and placed first. MCP tools are sorted
  by name and appended. Duplicates (same name) are removed — built-in tools
  win on conflict. This preserves stable prompt-cache positions.

  Mirrors `assembleToolPool` in `src/tools.ts`.
  """
  @spec assemble_tool_pool(map(), [map()]) :: [map()]
  def assemble_tool_pool(permission_context, mcp_tools) do
    builtin = get_tools(permission_context)
    allowed_mcp = filter_tools_by_deny_rules(mcp_tools, permission_context)

    sorted_builtin = Enum.sort_by(builtin, &tool_name/1)
    sorted_mcp = Enum.sort_by(allowed_mcp, &tool_name/1)

    (sorted_builtin ++ sorted_mcp)
    |> Enum.uniq_by(&tool_name/1)
  end

  @doc """
  Returns built-in tools and MCP tools combined without deduplication.

  Use when you need all tools for token counting or tool search threshold
  calculations and don't need cache-stable ordering.

  Mirrors `getMergedTools` in `src/tools.ts`.
  """
  @spec get_merged_tools(map(), [map()]) :: [map()]
  def get_merged_tools(permission_context, mcp_tools) do
    get_tools(permission_context) ++ mcp_tools
  end

  # ── Deny-rule filtering ────────────────────────────────────────────────────

  @doc """
  Filters `tools` by removing any tool that has a blanket deny rule in
  `permission_context`.

  A blanket deny rule matches the tool name (including `mcp__server`-prefix
  rules that strip all tools from a given MCP server) with no rule content —
  i.e. a deny with no path/command restriction.

  Mirrors `filterToolsByDenyRules` in `src/tools.ts`.
  """
  @spec filter_tools_by_deny_rules([map()], map()) :: [map()]
  def filter_tools_by_deny_rules(tools, permission_context) do
    deny_rules = Map.get(permission_context, :always_deny_rules, %{})

    Enum.reject(tools, fn tool ->
      name = tool_name(tool)
      mcp_info = Map.get(tool, :mcp_info)
      blanket_denied?(name, mcp_info, deny_rules)
    end)
  end

  # ── REPL-only primitives ───────────────────────────────────────────────────

  @doc """
  Returns the set of tool names that are hidden from direct use when REPL mode
  is enabled (they remain accessible inside the REPL VM).

  Mirrors `REPL_ONLY_TOOLS` in `src/tools/REPLTool/constants.ts`.
  """
  @spec repl_only_tools() :: MapSet.t(String.t())
  def repl_only_tools do
    MapSet.new(["Bash", "Read", "Edit", "Write"])
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  defp tool_name(%{name: name}), do: name
  defp tool_name(mod) when is_atom(mod), do: apply(mod, :name, [])

  defp tool_enabled?(%{is_enabled: f}) when is_function(f, 0) do
    try do
      f.()
    rescue
      _ -> false
    end
  end

  defp tool_enabled?(mod) when is_atom(mod) do
    try do
      apply(mod, :is_enabled?, [])
    rescue
      _ -> true
    end
  end

  defp tool_enabled?(_), do: true

  defp maybe_hide_repl_primitives(tools) do
    if repl_mode_enabled?() do
      has_repl = Enum.any?(tools, &(tool_name(&1) == "REPL"))

      if has_repl do
        primitives = repl_only_tools()
        Enum.reject(tools, &MapSet.member?(primitives, tool_name(&1)))
      else
        tools
      end
    else
      tools
    end
  end

  defp repl_mode_enabled? do
    # Delegates to the feature-flags module when available.
    if Code.ensure_loaded?(ClaudeCode.Features) do
      ClaudeCode.Features.enabled?(:repl_mode)
    else
      System.get_env("CLAUDE_CODE_REPL") == "1"
    end
  end

  # Returns true when the tool has a blanket deny rule (no rule content / path).
  defp blanket_denied?(name, mcp_info, deny_rules) do
    # Check exact name match.
    exact_denied = has_blanket_deny?(name, deny_rules)

    # For MCP tools, also check server-prefix rule (e.g. "mcp__my_server").
    server_denied =
      case mcp_info do
        %{server_name: server} ->
          prefix = "mcp__#{server}"
          has_blanket_deny?(prefix, deny_rules)

        _ ->
          false
      end

    exact_denied or server_denied
  end

  defp has_blanket_deny?(name, deny_rules) do
    # deny_rules is a map of %{source => [rule_maps]}.
    # A blanket deny has no :rule_content / "ruleContent".
    deny_rules
    |> Map.values()
    |> List.flatten()
    |> Enum.any?(fn rule ->
      rule_name = Map.get(rule, :tool_name) || Map.get(rule, "toolName") || ""
      rule_content = Map.get(rule, :rule_content) || Map.get(rule, "ruleContent")
      rule_name == name and is_nil(rule_content)
    end)
  rescue
    _ -> false
  end
end
