defmodule ClaudeCode.Utils.SetUtils do
  @moduledoc """
  Hot-path set operations on `MapSet`.

  Ported from: src/utils/set.ts

  ## Functions

    * `difference/2` — Elements in `a` that are not in `b`.
    * `intersects/2` — True when `a` and `b` share at least one element.
    * `every/2` — True when every element of `a` is also in `b`.
    * `union/2` — Elements in either `a` or `b`.
  """

  @doc """
  Returns a new `MapSet` containing the elements of `a` that are NOT in `b`.

  ## Examples

      iex> a = MapSet.new([1, 2, 3])
      iex> b = MapSet.new([2, 3, 4])
      iex> ClaudeCode.Utils.SetUtils.difference(a, b)
      MapSet.new([1])
  """
  @spec difference(MapSet.t(), MapSet.t()) :: MapSet.t()
  def difference(a, b), do: MapSet.difference(a, b)

  @doc """
  Returns true when `a` and `b` share at least one element.

  ## Examples

      iex> a = MapSet.new([1, 2])
      iex> b = MapSet.new([2, 3])
      iex> ClaudeCode.Utils.SetUtils.intersects(a, b)
      true
  """
  @spec intersects(MapSet.t(), MapSet.t()) :: boolean()
  def intersects(a, b) do
    if MapSet.size(a) == 0 or MapSet.size(b) == 0 do
      false
    else
      Enum.any?(a, &MapSet.member?(b, &1))
    end
  end

  @doc """
  Returns true when every element of `a` is also in `b`.

  ## Examples

      iex> a = MapSet.new([1, 2])
      iex> b = MapSet.new([1, 2, 3])
      iex> ClaudeCode.Utils.SetUtils.every(a, b)
      true
  """
  @spec every(MapSet.t(), MapSet.t()) :: boolean()
  def every(a, b) do
    Enum.all?(a, &MapSet.member?(b, &1))
  end

  @doc """
  Returns a new `MapSet` containing all elements from both `a` and `b`.

  ## Examples

      iex> a = MapSet.new([1, 2])
      iex> b = MapSet.new([2, 3])
      iex> ClaudeCode.Utils.SetUtils.union(a, b)
      MapSet.new([1, 2, 3])
  """
  @spec union(MapSet.t(), MapSet.t()) :: MapSet.t()
  def union(a, b), do: MapSet.union(a, b)
end
