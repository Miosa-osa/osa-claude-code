defmodule ClaudeCode.Utils.Generators do
  @moduledoc """
  Async-generator utilities for concurrent stream processing.

  Ported from: src/utils/generators.ts

  ## Overview

  Provides helpers for working with sequences of values produced
  concurrently, analogous to TypeScript's `AsyncGenerator` pattern.

  In Elixir, the `Stream` module and `Task`-based concurrency fill this role.
  This module wraps common generator patterns used in the TypeScript source:

    * Drain a stream and return the last value.
    * Drain all values into a list.
    * Convert a list into a lazy stream.
    * Run multiple streams concurrently up to a concurrency cap, merging
      their outputs as they arrive.

  ## Key Functions

    * `last/1` — Returns the last element emitted by a stream/enumerable.
    * `to_list/1` — Collects all elements into a list.
    * `from_list/1` — Wraps a list as a lazy `Stream`.
    * `all_concurrent/2` — Merges multiple enumerable-producing functions,
      respecting a concurrency cap.
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns the last element of `enumerable`, or raises when it is empty.

  ## Examples

      iex> ClaudeCode.Utils.Generators.last([1, 2, 3])
      3

      iex> ClaudeCode.Utils.Generators.last([])
      ** (RuntimeError) No items in generator
  """
  @spec last(Enumerable.t()) :: any()
  def last(enumerable) do
    result =
      Enum.reduce(enumerable, :no_value, fn item, _acc ->
        item
      end)

    case result do
      :no_value -> raise "No items in generator"
      value -> value
    end
  end

  @doc """
  Collects all elements of `enumerable` into a list.

  ## Examples

      iex> ClaudeCode.Utils.Generators.to_list(1..3)
      [1, 2, 3]
  """
  @spec to_list(Enumerable.t()) :: [any()]
  def to_list(enumerable), do: Enum.to_list(enumerable)

  @doc """
  Returns a lazy `Stream` that emits each element of `values` in order.

  ## Examples

      iex> ClaudeCode.Utils.Generators.from_list([1, 2, 3]) |> Enum.to_list()
      [1, 2, 3]
  """
  @spec from_list([any()]) :: Enumerable.t()
  def from_list(values) when is_list(values), do: Stream.map(values, & &1)

  @doc """
  Runs `generator_fns` (zero-arity functions that each return an enumerable)
  concurrently up to `concurrency_cap`, collecting all emitted values in
  arrival order.

  When `concurrency_cap` is `nil` or `:infinity`, all generators are started
  in parallel.

  Returns a list of all values produced across all generators.

  ## Examples

      iex> fns = [fn -> [1, 2] end, fn -> [3, 4] end]
      iex> ClaudeCode.Utils.Generators.all_concurrent(fns, 2) |> Enum.sort()
      [1, 2, 3, 4]
  """
  @spec all_concurrent([(() -> Enumerable.t())], pos_integer() | :infinity | nil) :: [any()]
  def all_concurrent(generator_fns, concurrency_cap \\ :infinity)
      when is_list(generator_fns) do
    cap = if concurrency_cap in [nil, :infinity], do: length(generator_fns), else: concurrency_cap

    generator_fns
    |> Task.async_stream(fn f -> Enum.to_list(f.()) end,
      max_concurrency: max(1, cap),
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, items} -> items end)
  end
end
