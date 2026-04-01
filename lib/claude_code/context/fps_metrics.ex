defmodule ClaudeCode.Context.FpsMetrics do
  @moduledoc """
  FPS metrics context.

  Provides access to a getter function for the current FPS metrics.  In the
  TypeScript source this is a React context that holds a `getFpsMetrics`
  callback; here we store the getter as an application-level registered
  function so any process can retrieve it.

  Ported from: src/context/fpsMetrics.tsx
  """

  @app_key {__MODULE__, :fps_metrics_getter}

  @typedoc """
  A zero-arity function that returns the current FPS metrics map (or `nil`
  when no metrics are available yet).
  """
  @type fps_metrics_getter :: (-> map() | nil)

  # ── Provider API ────────────────────────────────────────────────────────

  @doc """
  Registers `getter` as the active FPS metrics getter.

  Call this once during application start, passing a function that reads
  from wherever FPS tracking state lives in your application.
  """
  @spec register(fps_metrics_getter()) :: :ok
  def register(getter) when is_function(getter, 0) do
    :persistent_term.put(@app_key, getter)
  end

  @doc """
  Removes the registered FPS metrics getter.
  """
  @spec unregister() :: :ok
  def unregister do
    try do
      :persistent_term.erase(@app_key)
    rescue
      _ -> :ok
    end

    :ok
  end

  # ── Consumer API ────────────────────────────────────────────────────────

  @doc """
  Returns the registered FPS metrics getter, or `nil` if none has been set.

  Analogous to `useFpsMetrics()` in the TypeScript source.
  """
  @spec get_fps_metrics_getter() :: fps_metrics_getter() | nil
  def get_fps_metrics_getter do
    :persistent_term.get(@app_key, nil)
  end

  @doc """
  Invokes the registered getter and returns the current FPS metrics, or
  `nil` if no getter is registered.
  """
  @spec get_fps_metrics() :: map() | nil
  def get_fps_metrics do
    case get_fps_metrics_getter() do
      nil -> nil
      getter -> getter.()
    end
  end
end
