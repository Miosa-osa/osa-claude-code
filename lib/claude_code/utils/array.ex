defmodule ClaudeCode.Utils.Array do
  @moduledoc """
  Generic list/array utility functions.

  Ported from: src/utils/array.ts

  ## Functions

    * `intersperse/2` — Inserts a separator element between each list element.
    * `count/2` — Counts elements satisfying a predicate.
    * `uniq/1` — Removes duplicates while preserving order.
  """

  @doc """
  Inserts a separator between each element in `list`.

  The `separator_fn` receives the current index (1-based in the JS original,
  here 1-based as well to match semantics) and returns the separator value.

  ## Examples

      iex> ClaudeCode.Utils.Array.intersperse([:a, :b, :c], fn _i -> :sep end)
      [:a, :sep, :b, :sep, :c]
  """
  @spec intersperse([a], (pos_integer() -> a)) :: [a] when a: term()
  def intersperse(list, separator_fn) when is_list(list) and is_function(separator_fn, 1) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {item, 0} -> [item]
      {item, index} -> [separator_fn.(index), item]
    end)
  end

  @doc """
  Counts elements in `list` for which `pred` returns a truthy value.

  ## Examples

      iex> ClaudeCode.Utils.Array.count([1, 2, 3, 4], fn x -> rem(x, 2) == 0 end)
      2
  """
  @spec count([term()], (term() -> term())) :: non_neg_integer()
  def count(list, pred) when is_list(list) and is_function(pred, 1) do
    Enum.count(list, fn x -> pred.(x) end)
  end

  @doc """
  Returns the elements of `enumerable` with duplicates removed, preserving
  the first occurrence of each element.

  ## Examples

      iex> ClaudeCode.Utils.Array.uniq([1, 2, 1, 3, 2])
      [1, 2, 3]
  """
  @spec uniq(Enumerable.t()) :: [term()]
  def uniq(enumerable) do
    Enum.uniq(enumerable)
  end
end
