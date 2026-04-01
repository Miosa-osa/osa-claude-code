defmodule ClaudeCode.Services.ClaudeAiLimitsHook do
  @moduledoc """
  Reactive subscription hook for Claude.ai quota limit changes.

  Provides a functional interface for components that need to react to
  quota state transitions. In the TypeScript codebase this was a React hook
  (`useClaudeAiLimits`). In Elixir, the equivalent pattern is a GenServer
  or process that subscribes to limit changes and holds the current snapshot.

  ## Usage

  Processes that need live updates can use `subscribe/1` to receive a
  `{:claude_ai_limits_changed, limits}` message whenever the quota state
  changes. Use `current/0` for a synchronous point-in-time snapshot.

      # Subscribe from any process
      ClaudeCode.Services.ClaudeAiLimitsHook.subscribe(self())

      # Later, in a receive block or handle_info:
      def handle_info({:claude_ai_limits_changed, limits}, state) do
        IO.inspect(limits.status)
        {:noreply, %{state | limits: limits}}
      end

  Ported from: src/services/claudeAiLimitsHook.ts
  """

  alias ClaudeCode.Services.ClaudeAiLimits

  # ── Types ─────────────────────────────────────────────────────────────────

  @type limits :: ClaudeAiLimits.limits()

  # ── ETS storage ──────────────────────────────────────────────────────────

  @ets_subscribers :claude_ai_limits_hook_subscribers

  defp ensure_table do
    if :ets.whereis(@ets_subscribers) == :undefined do
      :ets.new(@ets_subscribers, [:named_table, :public, :set])
    end

    :ok
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Return the current Claude.ai quota limits snapshot.

  This is a synchronous, non-blocking call — no subscription is set up.
  """
  @spec current() :: limits()
  def current do
    ClaudeAiLimits.current_limits()
  end

  @doc """
  Subscribe `pid` to quota limit change notifications.

  When the limits change, `pid` receives `{:claude_ai_limits_changed, limits}`.
  Returns a reference that can be passed to `unsubscribe/1`.

  If `pid` is not alive when a change occurs the dead subscription is silently
  cleaned up.
  """
  @spec subscribe(pid :: pid()) :: reference()
  def subscribe(pid) when is_pid(pid) do
    ensure_table()
    ref = make_ref()
    :ets.insert(@ets_subscribers, {ref, pid})

    # Register a ClaudeAiLimits listener that forwards updates to the subscriber
    listener_ref =
      ClaudeAiLimits.add_listener(fn limits ->
        if Process.alive?(pid) do
          send(pid, {:claude_ai_limits_changed, limits})
        else
          # Lazily remove dead subscription
          unsubscribe(ref)
        end
      end)

    # Link the external listener ref to our subscription ref
    :ets.insert(@ets_subscribers, {ref, {pid, listener_ref}})
    ref
  end

  @doc """
  Unsubscribe a previously subscribed process.

  Safe to call with a stale or already-removed reference.
  """
  @spec unsubscribe(ref :: reference()) :: :ok
  def unsubscribe(ref) do
    ensure_table()

    case :ets.lookup(@ets_subscribers, ref) do
      [{^ref, {_pid, listener_ref}}] ->
        ClaudeAiLimits.remove_listener(listener_ref)
        :ets.delete(@ets_subscribers, ref)

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  Return `true` when the current quota status is `:rejected`.
  """
  @spec rejected?() :: boolean()
  def rejected? do
    current().status == :rejected
  end

  @doc """
  Return `true` when the current quota status is `:allowed_warning`.
  """
  @spec warning?() :: boolean()
  def warning? do
    current().status == :allowed_warning
  end

  @doc """
  Return `true` when the subscriber is currently using overage credits.
  """
  @spec using_overage?() :: boolean()
  def using_overage? do
    current()[:is_using_overage] == true
  end
end
