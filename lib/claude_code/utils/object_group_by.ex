defmodule ClaudeCode.Utils.ObjectGroupBy do
  @moduledoc """
  Generic group-by utility analogous to `Object.groupBy` (TC39 proposal).

  Ported from: src/utils/objectGroupBy.ts

  ## Overview

  Groups items from an enumerable into a map of lists, keyed by the result of
  applying `key_selector` to each item.

  In Elixir this is most naturally `Enum.group_by/2`, but this module provides
  an index-aware variant that passes both the item and its 0-based index to the
  selector function, matching the TypeScript signature.

  ## Key Functions

    * `group_by/2` — Group items by a key function `(item, index) -> key`.
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Groups the elements of `enumerable` into a map of lists.

  `key_selector` receives each item and its 0-based index and must return the
  key under which the item is placed.

  ## Examples

      iex> alias ClaudeCode.Utils.ObjectGroupBy
      iex> items = ["a", "bb", "ccc", "dd"]
      iex> result = ObjectGroupBy.group_by(items, fn item, _i -> String.length(item) end)
      iex> result[1]
      ["a"]
      iex> Enum.sort(result[2])
      ["bb", "dd"]
      iex> result[3]
      ["ccc"]
  """
  @spec group_by(Enumerable.t(), (any(), non_neg_integer() -> any())) :: %{any() => [any()]}
  def group_by(enumerable, key_selector) when is_function(key_selector, 2) do
    enumerable
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {item, index}, acc ->
      key = key_selector.(item, index)
      Map.update(acc, key, [item], &(&1 ++ [item]))
    end)
  end
end
