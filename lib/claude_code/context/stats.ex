defmodule ClaudeCode.Context.Stats do
  @moduledoc """
  Session statistics store — counters, gauges, histograms, and sets.

  In the TypeScript source, `StatsProvider` creates a `StatsStore` object and
  flushes it to the project config on process exit.  Here the store is
  implemented as a `GenServer` with the same four recording primitives.

  ## Primitives

  - `increment/2` — add `value` (default 1) to a named counter.
  - `set/2` — set a named gauge to an exact value.
  - `observe/2` — record a value in a named histogram (reservoir sampling).
  - `add/2` — add a string value to a named set.
  - `get_all/0` — return all metrics as a flat `%{string => number}` map.

  ## Histograms

  Histograms use Algorithm-R reservoir sampling (`RESERVOIR_SIZE = 1024`) and
  report `{name}_count`, `{name}_min`, `{name}_max`, `{name}_avg`,
  `{name}_p50`, `{name}_p95`, and `{name}_p99`.

  ## Sets

  Sets record unique string members and report `{name}` as the cardinality.

  Ported from: src/context/stats.tsx
  """

  use GenServer
  require Logger

  @reservoir_size 1_024

  @type t :: %{
          metrics: %{String.t() => number()},
          histograms: %{String.t() => histogram()},
          sets: %{String.t() => MapSet.t(String.t())}
        }

  @type histogram :: %{
          reservoir: [number()],
          count: non_neg_integer(),
          sum: number(),
          min: number(),
          max: number()
        }

  # ── Client API ──────────────────────────────────────────────────────────

  @doc "Adds `value` (default 1) to the named counter."
  @spec increment(GenServer.server(), String.t(), number()) :: :ok
  def increment(server \\ __MODULE__, name, value \\ 1) do
    GenServer.cast(server, {:increment, name, value})
  end

  @doc "Sets the named gauge to `value`."
  @spec set(GenServer.server(), String.t(), number()) :: :ok
  def set(server \\ __MODULE__, name, value) do
    GenServer.cast(server, {:set, name, value})
  end

  @doc "Records `value` in the named histogram."
  @spec observe(GenServer.server(), String.t(), number()) :: :ok
  def observe(server \\ __MODULE__, name, value) do
    GenServer.cast(server, {:observe, name, value})
  end

  @doc "Adds `value` to the named set."
  @spec add(GenServer.server(), String.t(), String.t()) :: :ok
  def add(server \\ __MODULE__, name, value) do
    GenServer.cast(server, {:add, name, value})
  end

  @doc "Returns all recorded metrics as a flat `%{name => number}` map."
  @spec get_all(GenServer.server()) :: %{String.t() => number()}
  def get_all(server \\ __MODULE__) do
    GenServer.call(server, :get_all)
  end

  # ── GenServer lifecycle ─────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, :ok, name: name)
  end

  @impl true
  def init(:ok) do
    {:ok, %{metrics: %{}, histograms: %{}, sets: %{}}}
  end

  # ── GenServer callbacks ─────────────────────────────────────────────────

  @impl true
  def handle_cast({:increment, name, value}, state) do
    metrics = Map.update(state.metrics, name, value, &(&1 + value))
    {:noreply, %{state | metrics: metrics}}
  end

  @impl true
  def handle_cast({:set, name, value}, state) do
    {:noreply, %{state | metrics: Map.put(state.metrics, name, value)}}
  end

  @impl true
  def handle_cast({:observe, name, value}, state) do
    h =
      Map.get(state.histograms, name, %{
        reservoir: [],
        count: 0,
        sum: 0,
        min: value,
        max: value
      })

    h = %{h | count: h.count + 1, sum: h.sum + value}
    h = if value < h.min, do: %{h | min: value}, else: h
    h = if value > h.max, do: %{h | max: value}, else: h

    reservoir =
      if length(h.reservoir) < @reservoir_size do
        h.reservoir ++ [value]
      else
        j = :rand.uniform(h.count) - 1

        if j < @reservoir_size do
          List.replace_at(h.reservoir, j, value)
        else
          h.reservoir
        end
      end

    {:noreply, %{state | histograms: Map.put(state.histograms, name, %{h | reservoir: reservoir})}}
  end

  @impl true
  def handle_cast({:add, name, value}, state) do
    sets = Map.update(state.sets, name, MapSet.new([value]), &MapSet.put(&1, value))
    {:noreply, %{state | sets: sets}}
  end

  @impl true
  def handle_call(:get_all, _from, state) do
    result = state.metrics

    result =
      Enum.reduce(state.histograms, result, fn {name, h}, acc ->
        if h.count == 0 do
          acc
        else
          sorted = Enum.sort(h.reservoir)

          acc
          |> Map.put("#{name}_count", h.count)
          |> Map.put("#{name}_min", h.min)
          |> Map.put("#{name}_max", h.max)
          |> Map.put("#{name}_avg", h.sum / h.count)
          |> Map.put("#{name}_p50", percentile(sorted, 50))
          |> Map.put("#{name}_p95", percentile(sorted, 95))
          |> Map.put("#{name}_p99", percentile(sorted, 99))
        end
      end)

    result =
      Enum.reduce(state.sets, result, fn {name, s}, acc ->
        Map.put(acc, name, MapSet.size(s))
      end)

    {:reply, result, state}
  end

  # ── Private: percentile ─────────────────────────────────────────────────

  defp percentile(sorted, _p) when length(sorted) == 0, do: 0.0

  defp percentile(sorted, p) do
    n = length(sorted)
    index = p / 100 * (n - 1)
    lower = trunc(index)
    upper = ceil(index)

    if lower == upper do
      Enum.at(sorted, lower)
    else
      lo = Enum.at(sorted, lower)
      hi = Enum.at(sorted, upper)
      lo + (hi - lo) * (index - lower)
    end
  end
end
