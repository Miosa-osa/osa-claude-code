defmodule ClaudeCode.Utils.Treeify do
  @moduledoc """
  Renders a nested map as a tree-formatted string for terminal display.

  Ported from: src/utils/treeify.ts

  ## Overview

  Converts a `TreeNode` (a nested map of string keys to either strings or
  other `TreeNode` maps) into a visual tree with ASCII branch characters.

  Circular references are detected and replaced with `"[Circular]"`.

  ## Usage

      iex> ClaudeCode.Utils.Treeify.treeify(%{"src" => %{"main.ex" => "file"}})
      "└ src\\n  └ main.ex: file"

  ## Options

    * `:show_values` — Include leaf values in output (default `true`).
    * `:hide_functions` — Skip function-valued keys (always ignored in Elixir; default `false`).
  """

  # Tree drawing characters
  @branch "├"
  @last_branch "└"
  @line "│"
  @empty " "

  @typedoc "A tree node — a map from string keys to either strings or nested tree nodes."
  @type tree_node :: %{optional(String.t()) => tree_node() | String.t()}

  @typedoc "Options for `treeify/2`."
  @type options :: [show_values: boolean()]

  @doc """
  Renders `obj` as a tree string.

  Returns `"(empty)"` when `obj` has no keys.

  ## Examples

      iex> ClaudeCode.Utils.Treeify.treeify(%{})
      "(empty)"

      iex> ClaudeCode.Utils.Treeify.treeify(%{"a" => "1", "b" => "2"})
      "├ a: 1\\n└ b: 2"
  """
  @spec treeify(tree_node(), options()) :: String.t()
  def treeify(obj, opts \\ []) when is_map(obj) do
    show_values = Keyword.get(opts, :show_values, true)
    visited = :ets.new(:treeify_visited, [:set, :private])

    try do
      keys = Map.keys(obj)

      if keys == [] do
        "(empty)"
      else
        lines = grow_branch(obj, "", true, 0, show_values, visited)
        Enum.join(lines, "\n")
      end
    after
      :ets.delete(visited)
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec grow_branch(term(), String.t(), boolean(), non_neg_integer(), boolean(), reference()) ::
          [String.t()]
  defp grow_branch(node, prefix, _is_last, _depth, show_values, _visited)
       when is_binary(node) do
    if show_values, do: [prefix <> node], else: []
  end

  defp grow_branch(node, prefix, _is_last, _depth, show_values, _visited)
       when not is_map(node) do
    if show_values, do: [prefix <> inspect(node)], else: []
  end

  defp grow_branch(node, prefix, _is_last, depth, show_values, visited)
       when is_map(node) do
    ref = :erlang.phash2(node)

    if :ets.member(visited, ref) do
      [prefix <> "[Circular]"]
    else
      :ets.insert(visited, {ref, true})

      keys = Map.keys(node) |> Enum.sort()
      last_index = length(keys) - 1

      Enum.flat_map(Enum.with_index(keys), fn {key, index} ->
        value = Map.get(node, key)
        is_last_key = index == last_index
        node_prefix = if depth == 0 and index == 0, do: "", else: prefix

        tree_char = if is_last_key, do: @last_branch, else: @branch
        key_str = if String.trim(key) == "", do: "", else: key
        line_base = node_prefix <> tree_char <> (if key_str != "", do: " " <> key_str, else: "")
        should_add_colon = String.trim(key) != ""

        cond do
          is_map(value) and :ets.member(visited, :erlang.phash2(value)) ->
            [line_base <> (if should_add_colon, do: ": ", else: " ") <> "[Circular]"]

          is_map(value) ->
            continuation_char = if is_last_key, do: @empty, else: @line
            next_prefix = node_prefix <> continuation_char <> " "
            [line_base | grow_branch(value, next_prefix, is_last_key, depth + 1, show_values, visited)]

          is_list(value) ->
            [line_base <> (if should_add_colon, do: ": ", else: " ") <> "[Array(#{length(value)})]"]

          show_values ->
            value_str = inspect(value)
            [line_base <> (if should_add_colon, do: ": ", else: " ") <> value_str]

          true ->
            [line_base]
        end
      end)
    end
  end
end
