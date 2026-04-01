defmodule ClaudeCode.Commands.DebugToolCall do
  @moduledoc """
  Debug tool call command — disabled stub.

  Ported from: src/commands/debug-tool-call/index.js

  The TypeScript source compiles to a disabled stub:
    `export default { isEnabled: () => false, isHidden: true, name: 'stub' }`

  Tool call debugging is only available to Anthropic employees. The module
  retains the command slot and exposes a helper for inspecting the last tool
  call in a message history (used by internal diagnostic tooling).
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "debug-tool-call"
  def description, do: "Debug tool call inspection"
  def enabled?, do: false
  def hidden?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Debug helpers (used programmatically)
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Extract the most recent tool-use block from the message history.

  Returns `{:ok, %{name: ..., input: ..., id: ...}}` or `{:error, :not_found}`.
  """
  @spec last_tool_use([map()]) ::
          {:ok, %{name: String.t(), input: map(), id: String.t()}} | {:error, :not_found}
  def last_tool_use(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn msg ->
      role = Map.get(msg, :role, Map.get(msg, "role"))
      content = Map.get(msg, :content, Map.get(msg, "content", []))

      if role in ["assistant", :assistant] and is_list(content) do
        Enum.find_value(content, fn block ->
          case block do
            %{"type" => "tool_use"} ->
              {:ok,
               %{
                 name: block["name"],
                 input: block["input"],
                 id: block["id"]
               }}

            %{type: :tool_use} ->
              {:ok,
               %{
                 name: block.name,
                 input: block.input,
                 id: block.id
               }}

            _ ->
              nil
          end
        end)
      end
    end)
    |> case do
      nil -> {:error, :not_found}
      result -> result
    end
  end

  @doc """
  Format a tool call for display.

  Returns a multi-line string showing the tool name, ID, and
  pretty-printed JSON input.
  """
  @spec format_tool_call(%{name: String.t(), input: map(), id: String.t()}) :: String.t()
  def format_tool_call(%{name: name, input: input, id: id}) do
    input_json =
      case Jason.encode(input, pretty: true) do
        {:ok, json} -> json
        _ -> inspect(input)
      end

    """
    Tool: #{name}
    ID:   #{id}
    Input:
    #{input_json}
    """
    |> String.trim()
  end
end
