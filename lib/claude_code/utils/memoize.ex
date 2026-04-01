defmodule ClaudeCode.Utils.Memoize do
  @moduledoc """
  TTL-based and LRU memoization helpers.

  Ported from: src/utils/memoize.ts

  ## Overview

  Provides `memoize_ttl/3` for stale-while-revalidate caching and a simple
  in-process LRU cache via `memoize_lru/3`.

  In Elixir, state must live somewhere — these helpers store cache state in
  an ETS table keyed by a caller-supplied table name (or created fresh when
  one is not provided).

  For most cases, prefer `ConCache` or `Cachex` from the ecosystem; these
  helpers exist as a zero-dependency port of the TypeScript originals.

  ## Usage

      # Create a memoized function with a 5-minute TTL
      fetch = ClaudeCode.Utils.Memoize.memoize_ttl(
        fn key -> expensive_call(key) end,
        :my_cache,
        ttl_ms: 5 * 60 * 1000
      )
      fetch.("some-key")

  ## Notes

  The ETS tables are created with `:public` visibility and `:set` type.
  They persist for the lifetime of the process that created them unless
  explicitly deleted.
  """

  @default_ttl_ms 5 * 60 * 1000

  # ---------------------------------------------------------------------------
  # TTL memoize
  # ---------------------------------------------------------------------------

  @doc """
  Returns a memoized version of `fun` that returns cached values while
  refreshing stale entries in the background.

  ## Behaviour

    - On a **cold miss**: calls `fun`, stores the result, returns it.
    - On a **fresh hit**: returns the cached value immediately.
    - On a **stale hit**: returns the stale value and spawns a background
      task to refresh (stale-while-revalidate).

  ## Parameters

    * `fun` — Arity-1 function to memoize.  The argument is used as the
      cache key (via `inspect/1`).
    * `table_name` — ETS table name.  Must be unique per memoized function.
    * `opts` — Keyword list; accepts `:ttl_ms` (default 5 minutes).

  Returns a function with the same arity as `fun`.
  """
  @spec memoize_ttl((term() -> result), atom(), keyword()) :: (term() -> result)
        when result: term()
  def memoize_ttl(fun, table_name, opts \\ []) when is_function(fun, 1) and is_atom(table_name) do
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    ensure_table(table_name)

    fn arg ->
      key = cache_key(arg)
      now = System.monotonic_time(:millisecond)

      case :ets.lookup(table_name, key) do
        [] ->
          value = fun.(arg)
          :ets.insert(table_name, {key, value, now, false})
          value

        [{^key, value, timestamp, refreshing}] ->
          if not refreshing and now - timestamp > ttl_ms do
            # Mark as refreshing to prevent multiple refreshes
            :ets.insert(table_name, {key, value, timestamp, true})

            # Spawn background refresh
            spawn(fn ->
              try do
                new_value = fun.(arg)
                :ets.insert(table_name, {key, new_value, System.monotonic_time(:millisecond), false})
              rescue
                _ ->
                  :ets.delete(table_name, key)
              end
            end)

            value
          else
            value
          end
      end
    end
  end

  @doc """
  Clears all entries from the given memoization table.
  """
  @spec clear(atom()) :: :ok
  def clear(table_name) when is_atom(table_name) do
    if :ets.whereis(table_name) != :undefined do
      :ets.delete_all_objects(table_name)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # LRU memoize
  # ---------------------------------------------------------------------------

  @doc """
  Returns a memoized version of `fun` with LRU eviction.

  Uses a `:set` ETS table with an access counter to approximate LRU.
  For high-throughput use cases, prefer `Cachex` or `ConCache` from Hex.

  ## Parameters

    * `fun` — Arity-1 function to memoize.
    * `table_name` — ETS table name.
    * `opts` — Keyword list; accepts `:max_size` (default 100).
  """
  @spec memoize_lru((term() -> result), atom(), keyword()) :: (term() -> result)
        when result: term()
  def memoize_lru(fun, table_name, opts \\ []) when is_function(fun, 1) and is_atom(table_name) do
    max_size = Keyword.get(opts, :max_size, 100)
    ensure_lru_table(table_name)

    fn arg ->
      key = cache_key(arg)
      now = System.monotonic_time(:millisecond)

      case :ets.lookup(table_name, key) do
        [{^key, value, _ts}] ->
          :ets.insert(table_name, {key, value, now})
          value

        [] ->
          value = fun.(arg)

          # Evict LRU entry if at capacity
          if :ets.info(table_name, :size) >= max_size do
            evict_lru(table_name)
          end

          :ets.insert(table_name, {key, value, now})
          value
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec ensure_table(atom()) :: atom()
  defp ensure_table(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    name
  end

  @spec ensure_lru_table(atom()) :: atom()
  defp ensure_lru_table(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    name
  end

  @spec evict_lru(atom()) :: :ok
  defp evict_lru(table_name) do
    # Find the entry with the oldest access time
    oldest =
      :ets.tab2list(table_name)
      |> Enum.min_by(fn {_k, _v, ts} -> ts end, fn -> nil end)

    case oldest do
      {key, _, _} -> :ets.delete(table_name, key)
      _ -> :ok
    end

    :ok
  end

  @spec cache_key(term()) :: String.t()
  defp cache_key(arg) when is_binary(arg), do: arg
  defp cache_key(arg), do: inspect(arg)
end
