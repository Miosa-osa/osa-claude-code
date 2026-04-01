defmodule ClaudeCode.Utils.CodeIndexing do
  @moduledoc """
  Detection of code-indexing tool usage from bash commands and MCP tools.

  Ported from: src/utils/codeIndexing.ts

  ## Overview

  Tracks usage of common code-indexing solutions (Sourcegraph, Cody, GitHub
  Copilot, etc.) both via CLI commands and MCP server integrations.

  ## Key Types

    * `t:code_indexing_tool/0` — Atom identifying a known tool.

  ## Key Functions

    * `detect_from_command/1` — Identifies a tool from a bash command string.
    * `detect_from_mcp_tool/1` — Identifies a tool from an MCP tool name.
    * `detect_from_mcp_server_name/1` — Identifies a tool from an MCP server name.
  """

  @typedoc "Normalized identifier for a known code-indexing tool."
  @type code_indexing_tool ::
          :sourcegraph
          | :hound
          | :seagoat
          | :bloop
          | :gitloop
          | :cody
          | :aider
          | :continue
          | :"github-copilot"
          | :cursor
          | :tabby
          | :codeium
          | :tabnine
          | :augment
          | :windsurf
          | :aide
          | :pieces
          | :qodo
          | :"amazon-q"
          | :gemini
          | :"claude-context"
          | :"code-index-mcp"
          | :"local-code-search"
          | :"autodev-codebase"
          | :openctx

  # ---------------------------------------------------------------------------
  # CLI command mapping
  # ---------------------------------------------------------------------------

  @cli_command_mapping %{
    "src" => :sourcegraph,
    "cody" => :cody,
    "aider" => :aider,
    "tabby" => :tabby,
    "tabnine" => :tabnine,
    "augment" => :augment,
    "pieces" => :pieces,
    "qodo" => :qodo,
    "aide" => :aide,
    "hound" => :hound,
    "seagoat" => :seagoat,
    "bloop" => :bloop,
    "gitloop" => :gitloop,
    "q" => :"amazon-q",
    "gemini" => :gemini
  }

  # ---------------------------------------------------------------------------
  # MCP server name patterns
  # ---------------------------------------------------------------------------

  # Each entry is {regex, tool_atom}
  @mcp_server_patterns [
    {~r/^sourcegraph$/i, :sourcegraph},
    {~r/^cody$/i, :cody},
    {~r/^openctx$/i, :openctx},
    {~r/^aider$/i, :aider},
    {~r/^continue$/i, :continue},
    {~r/^github[-_]?copilot$/i, :"github-copilot"},
    {~r/^copilot$/i, :"github-copilot"},
    {~r/^cursor$/i, :cursor},
    {~r/^tabby$/i, :tabby},
    {~r/^codeium$/i, :codeium},
    {~r/^tabnine$/i, :tabnine},
    {~r/^augment[-_]?code$/i, :augment},
    {~r/^augment$/i, :augment},
    {~r/^windsurf$/i, :windsurf},
    {~r/^aide$/i, :aide},
    {~r/^codestory$/i, :aide},
    {~r/^pieces$/i, :pieces},
    {~r/^qodo$/i, :qodo},
    {~r/^amazon[-_]?q$/i, :"amazon-q"},
    {~r/^gemini[-_]?code[-_]?assist$/i, :gemini},
    {~r/^gemini$/i, :gemini},
    {~r/^hound$/i, :hound},
    {~r/^seagoat$/i, :seagoat},
    {~r/^bloop$/i, :bloop},
    {~r/^gitloop$/i, :gitloop},
    {~r/^claude[-_]?context$/i, :"claude-context"},
    {~r/^code[-_]?index[-_]?mcp$/i, :"code-index-mcp"},
    {~r/^code[-_]?index$/i, :"code-index-mcp"},
    {~r/^local[-_]?code[-_]?search$/i, :"local-code-search"},
    {~r/^codebase$/i, :"autodev-codebase"},
    {~r/^autodev[-_]?codebase$/i, :"autodev-codebase"},
    {~r/^code[-_]?context$/i, :"claude-context"}
  ]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Detects if a bash command uses a known code-indexing CLI tool.

  Handles both direct invocation and `npx`/`bunx` wrappers.

  Returns the tool atom or `nil`.

  ## Examples

      iex> ClaudeCode.Utils.CodeIndexing.detect_from_command("src search 'pattern'")
      :sourcegraph

      iex> ClaudeCode.Utils.CodeIndexing.detect_from_command("ls -la")
      nil
  """
  @spec detect_from_command(String.t()) :: code_indexing_tool() | nil
  def detect_from_command(command) when is_binary(command) do
    trimmed = String.trim(command)
    words = String.split(trimmed, ~r/\s+/)

    case words do
      [] ->
        nil

      [first | rest] ->
        first_lc = String.downcase(first)

        if first_lc in ["npx", "bunx"] do
          case rest do
            [second | _] -> Map.get(@cli_command_mapping, String.downcase(second))
            _ -> nil
          end
        else
          Map.get(@cli_command_mapping, first_lc)
        end
    end
  end

  @doc """
  Detects if an MCP tool name corresponds to a code-indexing server.

  MCP tool names follow the format `mcp__serverName__toolName`.

  Returns the tool atom or `nil`.

  ## Examples

      iex> ClaudeCode.Utils.CodeIndexing.detect_from_mcp_tool("mcp__sourcegraph__search")
      :sourcegraph

      iex> ClaudeCode.Utils.CodeIndexing.detect_from_mcp_tool("mcp__filesystem__read")
      nil
  """
  @spec detect_from_mcp_tool(String.t()) :: code_indexing_tool() | nil
  def detect_from_mcp_tool(tool_name) when is_binary(tool_name) do
    if not String.starts_with?(tool_name, "mcp__") do
      nil
    else
      parts = String.split(tool_name, "__")

      case parts do
        [_mcp, server_name | _] when byte_size(server_name) > 0 ->
          detect_from_mcp_server_name(server_name)

        _ ->
          nil
      end
    end
  end

  @doc """
  Detects if an MCP server name corresponds to a code-indexing tool.

  Returns the tool atom or `nil`.

  ## Examples

      iex> ClaudeCode.Utils.CodeIndexing.detect_from_mcp_server_name("sourcegraph")
      :sourcegraph

      iex> ClaudeCode.Utils.CodeIndexing.detect_from_mcp_server_name("filesystem")
      nil
  """
  @spec detect_from_mcp_server_name(String.t()) :: code_indexing_tool() | nil
  def detect_from_mcp_server_name(server_name) when is_binary(server_name) do
    Enum.find_value(@mcp_server_patterns, fn {pattern, tool} ->
      if Regex.match?(pattern, server_name), do: tool
    end)
  end
end
