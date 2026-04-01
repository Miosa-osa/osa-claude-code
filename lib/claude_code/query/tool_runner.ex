defmodule ClaudeCode.Query.ToolRunner do
  @moduledoc """
  Executes a single tool_use block and returns the result.

  This module is the Elixir equivalent of `runTools` /
  `StreamingToolExecutor` in the TypeScript source.  It does not know
  about the loop — `ClaudeCode.Query.Query` owns orchestration.  Each
  `run/2` call is synchronous from the GenServer's perspective (though
  individual tool implementations may spawn tasks internally).

  ## Tool dispatch

  Tools are resolved by name from `params.tools`, which is a list of
  maps conforming to the project's tool_definition() type.  Each entry
  may optionally carry a `:handler` key (an MFA or anonymous function);
  if absent the module falls back to built-in dispatch via
  `ClaudeCode.Tools.Dispatch`.

  ## Return value

      %{content: String.t() | list(map()), is_error: boolean()}

  `:is_error` is `true` whenever the tool itself raised or returned an
  explicit error.  The content is always a string or list of content
  blocks — never `nil`.
  """

  require Logger

  alias ClaudeCode.Tools.Dispatch

  @type tool_use_block :: %{
          required(String.t()) => term()
        }

  @type tool_result :: %{
          content: String.t() | list(map()),
          is_error: boolean()
        }

  @type query_params :: map()

  @doc """
  Execute `block` and return the tool result.

  `block` is a raw API tool_use content block:

      %{
        "type"  => "tool_use",
        "id"    => "toolu_01...",
        "name"  => "read_file",
        "input" => %{"path" => "/foo/bar.txt"}
      }

  `params` is the current query_params map from `ClaudeCode.Query.Query`.
  """
  @spec run(tool_use_block(), query_params()) :: tool_result()
  def run(block, params) do
    name = block["name"] || block[:name]
    input = block["input"] || block[:input] || %{}
    tool_use_id = block["id"] || block[:id]

    Logger.debug("ToolRunner: executing #{name} (#{tool_use_id})")

    tool_def = find_tool(params[:tools] || [], name)

    result =
      if tool_def && Map.has_key?(tool_def, :handler) do
        run_custom_handler(tool_def.handler, name, input, params)
      else
        run_builtin(name, input, params)
      end

    normalize_result(result)
  rescue
    e ->
      Logger.error("ToolRunner: #{inspect(e.__struct__)} running #{inspect(e)}")
      %{content: Exception.message(e), is_error: true}
  end

  # ── Private ────────────────────────────────────────────────────────────────

  # Find a tool definition by name (string or atom key).
  defp find_tool(tools, name) do
    Enum.find(tools, fn t ->
      (t[:name] || t["name"]) == name
    end)
  end

  # Call a caller-supplied handler.  Supports:
  #   - {module, function, extra_args}  — called as module.function(name, input, params, extra_args...)
  #   - fun/3                           — called as fun.(name, input, params)
  defp run_custom_handler({m, f, extra}, name, input, params) do
    apply(m, f, [name, input, params | extra])
  end

  defp run_custom_handler(fun, name, input, params) when is_function(fun, 3) do
    fun.(name, input, params)
  end

  # Fall back to the project-wide built-in tool dispatch registry.
  defp run_builtin(name, input, params) do
    Dispatch.execute(name, input, params)
  end

  # Normalise whatever a tool handler returns into our standard shape.
  defp normalize_result(%{content: _} = result), do: result

  defp normalize_result({:ok, content}) when is_binary(content) do
    %{content: content, is_error: false}
  end

  defp normalize_result({:ok, content}) when is_list(content) do
    %{content: content, is_error: false}
  end

  defp normalize_result({:error, reason}) when is_binary(reason) do
    %{content: reason, is_error: true}
  end

  defp normalize_result({:error, reason}) do
    %{content: inspect(reason), is_error: true}
  end

  defp normalize_result(content) when is_binary(content) do
    %{content: content, is_error: false}
  end

  defp normalize_result(other) do
    %{content: inspect(other), is_error: false}
  end
end
