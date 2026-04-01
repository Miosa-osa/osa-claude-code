defmodule ClaudeCode.Context.ModalContext do
  @moduledoc """
  Modal context — tracks the active modal's dimensions and scroll ref.

  In the TypeScript source, this is a React context used to:
  - Suppress top-level framing inside a modal slot.
  - Size `Select` pagination to the modal's available rows rather than the
    terminal size.
  - Reset scroll when a tab switches.

  In Elixir there is no Ink rendering tree, so this module exposes a
  process-local context via the process dictionary.  A component that opens
  a modal calls `push/1`; when the modal is dismissed it calls `pop/0`.

  `nil` means "not inside a modal".

  Ported from: src/context/modalContext.tsx
  """

  @type modal_ctx :: %{
          rows: non_neg_integer(),
          columns: non_neg_integer(),
          scroll_ref: reference() | nil
        }

  @key __MODULE__

  # ── Provider helpers ────────────────────────────────────────────────────

  @doc """
  Pushes a new modal context onto the process-local stack.

  The caller is responsible for calling `pop/0` when the modal is dismissed.
  """
  @spec push(modal_ctx()) :: :ok
  def push(%{rows: _, columns: _} = ctx) do
    stack = Process.get(@key, [])
    Process.put(@key, [ctx | stack])
    :ok
  end

  @doc """
  Pops the innermost modal context from the process-local stack.

  Returns the popped context, or `nil` when the stack was already empty.
  """
  @spec pop() :: modal_ctx() | nil
  def pop do
    case Process.get(@key, []) do
      [] ->
        nil

      [head | rest] ->
        Process.put(@key, rest)
        head
    end
  end

  # ── Consumer API ────────────────────────────────────────────────────────

  @doc """
  Returns `true` when the calling process is inside an active modal.

  Analogous to `useIsInsideModal()` in the TypeScript source.
  """
  @spec inside_modal?() :: boolean()
  def inside_modal? do
    case Process.get(@key, []) do
      [] -> false
      _ -> true
    end
  end

  @doc """
  Returns the current modal context, or `nil` when not inside a modal.
  """
  @spec current() :: modal_ctx() | nil
  def current do
    case Process.get(@key, []) do
      [] -> nil
      [ctx | _] -> ctx
    end
  end

  @doc """
  Returns the effective `{rows, columns}` for the calling context.

  When inside a modal, returns the modal's inner dimensions.  Otherwise
  returns `fallback`.

  Analogous to `useModalOrTerminalSize(fallback)` in the TypeScript source.
  """
  @spec modal_or_terminal_size(%{rows: non_neg_integer(), columns: non_neg_integer()}) ::
          %{rows: non_neg_integer(), columns: non_neg_integer()}
  def modal_or_terminal_size(fallback) do
    case current() do
      nil -> fallback
      %{rows: rows, columns: columns} -> %{rows: rows, columns: columns}
    end
  end

  @doc """
  Returns the `scroll_ref` from the current modal context, or `nil`.

  Analogous to `useModalScrollRef()` in the TypeScript source.
  """
  @spec modal_scroll_ref() :: reference() | nil
  def modal_scroll_ref do
    case current() do
      nil -> nil
      %{scroll_ref: ref} -> ref
    end
  end
end
