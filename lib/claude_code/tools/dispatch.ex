defmodule ClaudeCode.Tools.Dispatch do
  @moduledoc """
  Built-in tool dispatcher.

  `ClaudeCode.Query.ToolRunner` calls `execute/3` when no caller-supplied
  `:handler` is attached to a tool definition.  This module resolves the tool
  module from `ClaudeCode.ToolRegistry` by name and delegates to its
  `execute/2` callback.

  ## Context building

  `execute/3` builds a minimal `ClaudeCode.Tool.tool_use_context/0` from the
  query params map so that tool modules receive a conformant context even when
  called through the dispatch path (rather than through the full session layer).

  ## Error handling

  If the tool name is unknown, a structured `{:error, message}` is returned.
  Any exception raised inside a tool's `execute/2` is caught and surfaced as an
  error result — the query loop never crashes due to a misbehaving tool.
  """

  require Logger

  alias ClaudeCode.Tool
  alias ClaudeCode.ToolRegistry

  @doc """
  Dispatch a tool call by `name` with `input` and current query `params`.

  Returns one of:

    * `{:ok, content}` / `{:ok, %{content: _, is_error: _}}` — tool succeeded
    * `{:error, reason}` — tool not found, permission denied, or raised

  The return value is normalised by `ClaudeCode.Query.ToolRunner.normalize_result/1`,
  so any shape that `normalize_result/1` accepts is acceptable here.
  """
  @spec execute(String.t(), map(), map()) :: {:ok, String.t() | map()} | {:error, term()}
  def execute(name, input, params) do
    case find_tool(name) do
      nil ->
        Logger.warning("[Dispatch] Unknown tool: #{inspect(name)}")
        {:error, "Unknown tool: #{name}"}

      tool_module when is_atom(tool_module) ->
        context = build_context(params)
        run_tool(tool_module, input, context)

      %{mcp_info: _} = mcp_tool ->
        # MCP tools are dispatched separately; this path should not be reached
        # through ToolRunner for MCP calls, but we handle it gracefully.
        Logger.warning("[Dispatch] MCP tool #{inspect(mcp_tool[:name])} reached built-in dispatch — skipping")
        {:error, "MCP tool #{name} must be dispatched via the MCP client"}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp find_tool(name) do
    if Process.whereis(ToolRegistry) do
      case ToolRegistry.get_tool(name) do
        {:ok, tool} -> tool
        :error -> nil
      end
    else
      # Registry not started (e.g. in test environments); fall back to a static
      # linear scan of the built-in module list.
      find_builtin_by_name(name)
    end
  end

  @builtin_modules [
    ClaudeCode.Tools.Agent,
    ClaudeCode.Tools.TaskOutput,
    ClaudeCode.Tools.Bash,
    ClaudeCode.Tools.Glob,
    ClaudeCode.Tools.Grep,
    ClaudeCode.Tools.ExitPlanMode,
    ClaudeCode.Tools.FileRead,
    ClaudeCode.Tools.FileEdit,
    ClaudeCode.Tools.FileWrite,
    ClaudeCode.Tools.NotebookEdit,
    ClaudeCode.Tools.WebFetch,
    ClaudeCode.Tools.TodoWrite,
    ClaudeCode.Tools.WebSearch,
    ClaudeCode.Tools.TaskStop,
    ClaudeCode.Tools.AskUserQuestion,
    ClaudeCode.Tools.Skill,
    ClaudeCode.Tools.EnterPlanMode,
    ClaudeCode.Tools.SendMessage,
    ClaudeCode.Tools.Brief,
    ClaudeCode.Tools.ListMcpResources,
    ClaudeCode.Tools.ReadMcpResource,
    ClaudeCode.Tools.ToolSearch
  ]

  defp find_builtin_by_name(name) do
    Tool.find_by_name(@builtin_modules, name)
  end

  defp run_tool(tool_module, input, context) do
    case tool_module.validate_input(input, context) do
      :ok ->
        case tool_module.execute(input, context) do
          {:ok, %{data: data}} ->
            content =
              case data do
                s when is_binary(s) -> s
                other -> inspect(other)
              end

            {:ok, content}

          {:ok, result} ->
            {:ok, result}

          {:error, _} = err ->
            err
        end

      {:error, message, _code} ->
        {:error, message}
    end
  rescue
    e ->
      Logger.error("[Dispatch] #{tool_module}.execute raised: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp build_context(params) do
    %{
      abort_ref: :none,
      working_directory: params[:working_directory] || File.cwd!(),
      options: %{
        model: params[:model] || "claude-sonnet-4-5",
        debug: false,
        verbose: params[:verbose] || false,
        is_non_interactive_session: true
      }
    }
  end
end
