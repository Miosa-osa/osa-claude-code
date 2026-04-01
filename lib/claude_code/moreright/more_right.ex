defmodule ClaudeCode.MoreRight do
  @moduledoc """
  Stub for the moreright hook system.

  Ported from: src/moreright/useMoreRight.tsx

  The real `useMoreRight` hook is internal-only (Anthropic employees). The
  TypeScript source ships a stub for external builds that returns no-op
  callbacks. This Elixir module mirrors that stub: all callbacks are no-ops
  and `on_before_query/3` always returns `true` (proceed).

  Internal builds should override the behaviour by providing their own
  implementation module that satisfies the `ClaudeCode.MoreRight.Behaviour`
  callback contract.
  """

  @behaviour ClaudeCode.MoreRight.Behaviour

  @impl true
  def on_before_query(_input, _all_messages, _n), do: {:ok, true}

  @impl true
  def on_turn_complete(_all_messages, _aborted), do: :ok
end

defmodule ClaudeCode.MoreRight.Behaviour do
  @moduledoc """
  Callback contract for the moreright hook system.

  Internal builds implement this module to provide additional per-query and
  per-turn processing. External / open-source builds use the stub in
  `ClaudeCode.MoreRight`.
  """

  @doc """
  Called before each query. Return `{:ok, true}` to proceed or `{:ok, false}`
  to abort the query.
  """
  @callback on_before_query(input :: String.t(), all_messages :: list(), n :: non_neg_integer()) ::
              {:ok, boolean()}

  @doc """
  Called after each turn completes.
  """
  @callback on_turn_complete(all_messages :: list(), aborted :: boolean()) :: :ok
end
