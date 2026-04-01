defmodule ClaudeCode.Utils.CircularBuffer do
  @moduledoc """
  Fixed-size circular buffer that automatically evicts the oldest item when full.

  Ported from: src/utils/CircularBuffer.ts

  ## Overview

  Maintains a rolling window of at most `capacity` items.  New items added when
  the buffer is full silently replace the oldest entry (FIFO eviction).

  The buffer is represented as a persistent struct, making it safe to share
  across processes without mutation races.

  ## Usage

      buf = ClaudeCode.Utils.CircularBuffer.new(3)
      buf = ClaudeCode.Utils.CircularBuffer.add(buf, :a)
      buf = ClaudeCode.Utils.CircularBuffer.add(buf, :b)
      buf = ClaudeCode.Utils.CircularBuffer.add(buf, :c)
      buf = ClaudeCode.Utils.CircularBuffer.add(buf, :d)   # evicts :a
      ClaudeCode.Utils.CircularBuffer.to_list(buf)
      # => [:b, :c, :d]
  """

  @enforce_keys [:capacity, :buffer, :head, :size]
  defstruct [:capacity, :buffer, :head, :size]

  @type t() :: %__MODULE__{
          capacity: pos_integer(),
          buffer: tuple(),
          head: non_neg_integer(),
          size: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Creates a new circular buffer with the given `capacity`.

  ## Examples

      iex> buf = ClaudeCode.Utils.CircularBuffer.new(3)
      iex> ClaudeCode.Utils.CircularBuffer.length(buf)
      0
  """
  @spec new(pos_integer()) :: t()
  def new(capacity) when is_integer(capacity) and capacity > 0 do
    %__MODULE__{
      capacity: capacity,
      buffer: :erlang.make_tuple(capacity, nil),
      head: 0,
      size: 0
    }
  end

  @doc """
  Adds `item` to the buffer.

  When the buffer is full the oldest item is silently evicted.

  ## Examples

      iex> buf = ClaudeCode.Utils.CircularBuffer.new(2)
      iex> buf = ClaudeCode.Utils.CircularBuffer.add(buf, 1)
      iex> buf = ClaudeCode.Utils.CircularBuffer.add(buf, 2)
      iex> buf = ClaudeCode.Utils.CircularBuffer.add(buf, 3)
      iex> ClaudeCode.Utils.CircularBuffer.to_list(buf)
      [2, 3]
  """
  @spec add(t(), any()) :: t()
  def add(%__MODULE__{capacity: cap, buffer: buf, head: head, size: size} = cb, item) do
    new_buf = :erlang.setelement(head + 1, buf, item)
    new_head = rem(head + 1, cap)
    new_size = min(size + 1, cap)
    %{cb | buffer: new_buf, head: new_head, size: new_size}
  end

  @doc """
  Adds all `items` to the buffer in order.
  """
  @spec add_all(t(), [any()]) :: t()
  def add_all(cb, items) when is_list(items) do
    Enum.reduce(items, cb, &add(&2, &1))
  end

  @doc """
  Returns the most recent `count` items from the buffer, oldest-first.

  Returns fewer items when the buffer holds fewer than `count` items.

  ## Examples

      iex> buf = ClaudeCode.Utils.CircularBuffer.new(5)
      iex> buf = ClaudeCode.Utils.CircularBuffer.add_all(buf, [1, 2, 3, 4, 5])
      iex> ClaudeCode.Utils.CircularBuffer.get_recent(buf, 3)
      [3, 4, 5]
  """
  @spec get_recent(t(), non_neg_integer()) :: [any()]
  def get_recent(%__MODULE__{capacity: cap, buffer: buf, head: head, size: size}, count) do
    available = min(count, size)

    if available == 0 do
      []
    else
      start =
        if size < cap do
          0
        else
          head
        end

      for i <- 0..(available - 1) do
        idx = rem(start + size - available + i, cap)
        :erlang.element(idx + 1, buf)
      end
    end
  end

  @doc """
  Returns all items in the buffer from oldest to newest.

  ## Examples

      iex> buf = ClaudeCode.Utils.CircularBuffer.new(3)
      iex> buf = ClaudeCode.Utils.CircularBuffer.add_all(buf, [1, 2, 3])
      iex> ClaudeCode.Utils.CircularBuffer.to_list(buf)
      [1, 2, 3]
  """
  @spec to_list(t()) :: [any()]
  def to_list(%__MODULE__{size: 0}), do: []

  def to_list(%__MODULE__{capacity: cap, buffer: buf, head: head, size: size}) do
    start = if size < cap, do: 0, else: head

    for i <- 0..(size - 1) do
      idx = rem(start + i, cap)
      :erlang.element(idx + 1, buf)
    end
  end

  @doc """
  Returns a cleared (empty) version of `cb`.
  """
  @spec clear(t()) :: t()
  def clear(%__MODULE__{capacity: cap}) do
    new(cap)
  end

  @doc """
  Returns the current number of items in the buffer.

  ## Examples

      iex> buf = ClaudeCode.Utils.CircularBuffer.new(10)
      iex> buf = ClaudeCode.Utils.CircularBuffer.add(buf, :x)
      iex> ClaudeCode.Utils.CircularBuffer.length(buf)
      1
  """
  @spec length(t()) :: non_neg_integer()
  def length(%__MODULE__{size: size}), do: size
end
