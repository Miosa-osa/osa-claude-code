defmodule ClaudeCode.Utils.Bash.Parser do
  @moduledoc """
  High-level bash command parser.

  Ported from `src/utils/bash/parser.ts`.

  Wraps `ClaudeCode.Utils.Bash.BashParser` with the additional logic that
  the TypeScript parser.ts adds on top of bashParser.ts:

  * `parse_command/1` — returns a `ParsedCommandData` struct (rootNode,
    envVars, commandNode, originalCommand).
  * `parse_command_raw/1` — skips the FindCommandNode/extractEnvVars
    post-processing used by `parseForSecurity` in ast.ts; returns a
    `Node.t()`, `nil`, or `:parse_aborted`.
  * `PARSE_ABORTED` sentinel — `:parse_aborted` atom; callers that receive
    this must treat the command as "too-complex", NOT "parse unavailable".

  ## Tree-sitter NIF note

  The TypeScript source can load a native NAPI tree-sitter-bash module for
  improved accuracy.  This Elixir port uses the pure-Elixir
  `BashParser` by default.  If you add an Erlang NIF that wraps tree-sitter-bash,
  override `do_parse_raw/1` to call it and keep the pure-Elixir path as
  fallback.
  """

  alias ClaudeCode.Utils.Bash.BashParser
  alias ClaudeCode.Utils.Bash.Node

  @max_command_length 10_000

  # Sentinel used by parseCommandRaw in the TS source; callers must treat this
  # as fail-closed (too-complex), not as parse-unavailable.
  @parse_aborted :parse_aborted

  @type parsed_command_data :: %{
          root_node: Node.t(),
          env_vars: [String.t()],
          command_node: Node.t() | nil,
          original_command: String.t()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Return the parse-aborted sentinel atom."
  @spec parse_aborted() :: :parse_aborted
  def parse_aborted, do: @parse_aborted

  @doc """
  Parse `command` and return a `ParsedCommandData` map, or `nil` when the
  command is empty, too long, or parsing fails.
  """
  @spec parse_command(String.t()) :: parsed_command_data() | nil
  def parse_command(command)
  def parse_command(""), do: nil
  def parse_command(cmd) when byte_size(cmd) > @max_command_length, do: nil

  def parse_command(cmd) do
    case do_parse_raw(cmd) do
      nil ->
        nil

      @parse_aborted ->
        nil

      root_node ->
        command_node = find_command_node(root_node, nil)
        env_vars = extract_env_vars(command_node)

        %{
          root_node: root_node,
          env_vars: env_vars,
          command_node: command_node,
          original_command: cmd
        }
    end
  end

  @doc """
  Raw parse — skips `find_command_node/2` and `extract_env_vars/1`.

  Returns:
  * `Node.t()` — parse succeeded
  * `nil` — module not loaded / feature disabled / empty / over-length
  * `:parse_aborted` — module loaded but parse aborted (timeout / node budget)
  """
  @spec parse_command_raw(String.t()) :: Node.t() | nil | :parse_aborted
  def parse_command_raw(command)
  def parse_command_raw(""), do: nil
  def parse_command_raw(cmd) when byte_size(cmd) > @max_command_length, do: nil
  def parse_command_raw(cmd), do: do_parse_raw(cmd)

  @doc """
  Extract command arguments from a command node.

  Handles both `command` and `declaration_command` node types.
  Ported from `extractCommandArguments` in parser.ts.
  """
  @spec extract_command_arguments(Node.t()) :: [String.t()]
  def extract_command_arguments(%Node{type: "declaration_command"} = node) do
    declaration_commands = ~w(export declare typeset readonly local unset unsetenv)
    first = List.first(node.children)

    if first && first.text in declaration_commands do
      [first.text]
    else
      []
    end
  end

  def extract_command_arguments(%Node{} = node) do
    argument_types = ~w(word string raw_string number)

    {args, _found_cmd} =
      Enum.reduce(node.children, {[], false}, fn child, {acc, found_cmd} ->
        cond do
          child.type == "variable_assignment" ->
            {acc, found_cmd}

          child.type == "command_name" or (not found_cmd and child.type == "word") ->
            {acc ++ [child.text], true}

          child.type in argument_types ->
            {acc ++ [strip_quotes(child.text)], found_cmd}

          child.type in ~w(command_substitution process_substitution) ->
            # stop at substitutions
            throw({:break, acc, found_cmd})

          true ->
            {acc, found_cmd}
        end
      end)

    args
  catch
    {:break, acc, _} -> acc
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Internal parse dispatch.  Override this to plug in a NIF.
  defp do_parse_raw(cmd) do
    case BashParser.parse(cmd) do
      nil -> @parse_aborted
      node -> node
    end
  rescue
    _ -> @parse_aborted
  end

  @declaration_commands ~w(export declare typeset readonly local)
  @argument_types ~w(word string raw_string number)
  @substitution_types ~w(command_substitution process_substitution)
  @command_types ~w(command declaration_command)

  defp find_command_node(%Node{type: type} = node, parent) when type in @command_types do
    if parent do
      node
    else
      node
    end
  end

  defp find_command_node(%Node{type: "variable_assignment"} = node, parent) when not is_nil(parent) do
    Enum.find(parent.children, fn c ->
      c.type in @command_types and c.start_index > node.start_index
    end)
  end

  defp find_command_node(%Node{type: "pipeline"} = node, _parent) do
    Enum.find_value(node.children, fn child ->
      find_command_node(child, node)
    end)
  end

  defp find_command_node(%Node{type: "redirected_statement"} = node, _parent) do
    Enum.find(node.children, fn c -> c.type in @command_types end)
  end

  defp find_command_node(%Node{} = node, _parent) do
    Enum.find_value(node.children, fn child ->
      find_command_node(child, node)
    end)
  end

  defp extract_env_vars(nil), do: []
  defp extract_env_vars(%Node{type: type}) when type != "command", do: []

  defp extract_env_vars(%Node{children: children}) do
    {vars, _} =
      Enum.reduce_while(children, {[], false}, fn child, {acc, _} ->
        cond do
          child.type == "variable_assignment" ->
            {:cont, {[child.text | acc], false}}

          child.type in ["command_name", "word"] ->
            {:halt, {acc, true}}

          true ->
            {:cont, {acc, false}}
        end
      end)

    Enum.reverse(vars)
  end

  defp strip_quotes(text) do
    len = String.length(text)

    if len >= 2 do
      first = String.first(text)
      last = String.last(text)

      if (first == "\"" and last == "\"") or (first == "'" and last == "'") do
        String.slice(text, 1, len - 2)
      else
        text
      end
    else
      text
    end
  end
end
