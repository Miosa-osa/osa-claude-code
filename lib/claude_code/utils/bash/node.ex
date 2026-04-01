defmodule ClaudeCode.Utils.Bash.Node do
  @moduledoc """
  Core AST node type for the bash parser, equivalent to the `TsNode` / `Node`
  types in the TypeScript source (bashParser.ts, parser.ts).

  All positions are UTF-8 byte offsets (not character indices), matching
  tree-sitter-bash conventions. For ASCII text byte offsets equal character
  indices; for multi-byte code-points they diverge — callers that slice text
  must use `:binary.part/3` or `String.slice/3` carefully.
  """

  @type t :: %__MODULE__{
          type: String.t(),
          text: String.t(),
          start_index: non_neg_integer(),
          end_index: non_neg_integer(),
          children: [t()]
        }

  defstruct type: "",
            text: "",
            start_index: 0,
            end_index: 0,
            children: []

  @doc "Build a leaf node (no children)."
  def leaf(type, text, start_index, end_index) do
    %__MODULE__{
      type: type,
      text: text,
      start_index: start_index,
      end_index: end_index,
      children: []
    }
  end

  @doc "Build an interior node."
  def interior(type, text, start_index, end_index, children) do
    %__MODULE__{
      type: type,
      text: text,
      start_index: start_index,
      end_index: end_index,
      children: children
    }
  end

  @doc """
  Depth-first pre-order walk.  Calls `visitor.(node)` for every node.
  Returns `:ok`.
  """
  def visit(%__MODULE__{} = node, visitor) when is_function(visitor, 1) do
    visitor.(node)
    Enum.each(node.children, &visit(&1, visitor))
  end

  @doc """
  Depth-first walk that accumulates a value.  `fun.(node, acc)` must return
  the new accumulator.
  """
  def reduce(%__MODULE__{} = node, acc, fun) when is_function(fun, 2) do
    acc2 = fun.(node, acc)
    Enum.reduce(node.children, acc2, &reduce(&1, &2, fun))
  end
end
