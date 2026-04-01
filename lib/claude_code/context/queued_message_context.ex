defmodule ClaudeCode.Context.QueuedMessageContext do
  @moduledoc """
  Context value for messages that are rendered inside a queued-message
  container.

  In the TypeScript source, `QueuedMessageProvider` wraps its children in a
  `Box` with `paddingX` and provides `QueuedMessageContext` so descendants know:

  - `is_queued: true` — the message is inside a queue container.
  - `is_first: boolean` — whether it is the first item in the queue.
  - `padding_width: integer` — total horizontal padding (padding_x * 2).

  In Elixir, this is stored in the calling process's dictionary so that
  rendering functions deep in the call stack can read it without threading
  the value through every parameter.

  Ported from: src/context/QueuedMessageContext.tsx
  """

  @type context_value :: %{
          is_queued: boolean(),
          is_first: boolean(),
          padding_width: non_neg_integer()
        }

  @padding_x 2
  @key __MODULE__

  # ── Provider API ────────────────────────────────────────────────────────

  @doc """
  Pushes a queued-message context for the duration of `fun/0`.

  Options:
  - `is_first:` — whether this is the first message in the queue.
  - `use_brief_layout:` — when `true`, `padding_x` is 0.

  Returns whatever `fun` returns.
  """
  @spec with_queued_message(keyword(), (-> result)) :: result when result: var
  def with_queued_message(opts \\ [], fun) do
    is_first = Keyword.get(opts, :is_first, false)
    use_brief_layout = Keyword.get(opts, :use_brief_layout, false)
    padding = if use_brief_layout, do: 0, else: @padding_x

    value = %{
      is_queued: true,
      is_first: is_first,
      padding_width: padding * 2
    }

    old = Process.get(@key)
    Process.put(@key, value)

    try do
      fun.()
    after
      if old == nil do
        Process.delete(@key)
      else
        Process.put(@key, old)
      end
    end
  end

  # ── Consumer API ────────────────────────────────────────────────────────

  @doc """
  Returns the current queued-message context value, or `nil` when not inside
  a `with_queued_message/2` call.

  Analogous to `useQueuedMessage()` in the TypeScript source.
  """
  @spec get() :: context_value() | nil
  def get do
    Process.get(@key)
  end

  @doc """
  Returns `true` when the calling context is inside a queued-message
  container.
  """
  @spec queued?() :: boolean()
  def queued? do
    case get() do
      nil -> false
      %{is_queued: v} -> v
    end
  end

  @doc """
  Returns the `padding_width` for the current queued-message container, or
  `0` when not inside one.
  """
  @spec padding_width() :: non_neg_integer()
  def padding_width do
    case get() do
      nil -> 0
      %{padding_width: w} -> w
    end
  end
end
