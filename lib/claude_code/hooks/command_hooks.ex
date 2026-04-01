defmodule ClaudeCode.Hooks.CommandHooks do
  @moduledoc """
  Keyboard binding, command queue, and input routing hooks.

  Ports the following TypeScript hooks:
  - useCommandKeybindings.tsx — registers per-command keyboard shortcuts
  - useGlobalKeybindings.tsx — registers global keybindings (Ctrl+T, Ctrl+O, etc.)
  - useExitOnCtrlCD.ts — double-press Ctrl+C or Ctrl+D to exit
  - useExitOnCtrlCDWithKeybindings.ts — convenience wrapper wiring exit to keybindings
  - useCommandQueue.ts — processes the unified command queue
  - useQueueProcessor.ts — drains queued commands when idle
  - useDeferredHookMessages.ts — defers hook-generated messages until after render
  - useMailboxBridge.ts — polls the session mailbox for incoming SDK messages
  - useReplBridge.tsx — WebSocket bridge to external REPL clients (SDK / remote)
  - useCancelRequest.ts — cancels the current in-flight request
  - useNotifyAfterTimeout.ts — desktop notification after idle timeout
  - usePrStatus.ts — polls GitHub PR review status

  In Elixir:
  - Keybindings are registered with `ClaudeCode.Keybindings`
  - Command queue is an Agent/GenServer holding `QueuedCommand` structs
  - Mailbox bridge is a GenServer that polls a process mailbox
  - REPL bridge is `ClaudeCode.Bridge.ReplBridge` (WebSocket GenServer)
  - Cancel request sends an abort signal via the session's AbortController equivalent
  - Desktop notifications use `ClaudeCode.Services.Notifier`
  - PR status is polled by a `GenServer` with a 60s interval
  """

  require Logger

  alias ClaudeCode.State.Store

  @pubsub ClaudeCode.PubSub
  @pr_poll_interval_ms 60_000
  @pr_slow_threshold_ms 4_000
  @pr_idle_stop_ms 60 * 60_000
  @interaction_threshold_ms 6_000

  # ---------------------------------------------------------------------------
  # useExitOnCtrlCD — double-press Ctrl+C / Ctrl+D exit
  # ---------------------------------------------------------------------------

  @type exit_state :: :idle | :first_press | :exiting

  @doc """
  Processes a Ctrl+C or Ctrl+D keypress. Returns `{new_state, action}`.

  - `{:idle, :first_press}` → first press, show "Press again to exit"
  - `{:first_press, :exit}` → second press within window, trigger exit
  - `{:idle, :interrupt}` → single press handled by interrupt callback

  Replaces: useExitOnCtrlCD.ts
  """
  @spec handle_exit_keypress(
          state :: exit_state(),
          key :: :ctrl_c | :ctrl_d,
          interrupt_fn :: (() -> boolean()) | nil
        ) :: {exit_state(), :first_press | :exit | :interrupt | :noop}
  def handle_exit_keypress(:first_press, _key, _interrupt_fn) do
    {:idle, :exit}
  end

  def handle_exit_keypress(:idle, key, interrupt_fn) when key in [:ctrl_c, :ctrl_d] do
    handled =
      if interrupt_fn do
        interrupt_fn.()
      else
        false
      end

    if handled do
      {:idle, :interrupt}
    else
      {:first_press, :first_press}
    end
  end

  def handle_exit_keypress(state, _key, _interrupt_fn), do: {state, :noop}

  @doc """
  Schedules a timer to reset the exit state back to :idle.

  Replaces: timeout in useExitOnCtrlCD.ts
  """
  @spec schedule_exit_state_reset(delay_ms :: non_neg_integer()) :: reference()
  def schedule_exit_state_reset(delay_ms \\ 1500) do
    Process.send_after(self(), :reset_exit_state, delay_ms)
  end

  # ---------------------------------------------------------------------------
  # useCommandQueue / useQueueProcessor — command queue processing
  # ---------------------------------------------------------------------------

  @type command_priority :: :now | :next | :later

  @type queued_command :: %{
          content: String.t(),
          priority: command_priority(),
          source: atom(),
          enqueued_at: integer()
        }

  @doc """
  Enqueues a command into the session command queue.

  Replaces: enqueue() from useCommandQueue.ts / messageQueueManager.ts
  """
  @spec enqueue_command(
          session_id :: String.t(),
          content :: String.t(),
          priority :: command_priority()
        ) :: :ok
  def enqueue_command(session_id, content, priority \\ :next) do
    cmd = %{
      content: content,
      priority: priority,
      source: :user,
      enqueued_at: System.monotonic_time(:millisecond)
    }

    ClaudeCode.Utils.MessageQueueManager.enqueue(session_id, cmd)
    Phoenix.PubSub.broadcast(@pubsub, "session:#{session_id}", :command_queued)
    :ok
  end

  @doc """
  Dequeues the next command, respecting priority order: now > next > later.
  Returns `{:ok, command}` or `:empty`.

  Replaces: dequeue() from messageQueueManager.ts
  """
  @spec dequeue_command(session_id :: String.t()) ::
          {:ok, queued_command()} | :empty
  def dequeue_command(session_id) do
    ClaudeCode.Utils.MessageQueueManager.dequeue(session_id)
  end

  @doc """
  Returns true when the queue can be processed: no active query, no blocking UI.

  Replaces: processQueueIfReady() from useQueueProcessor.ts
  """
  @spec queue_ready_to_process?(
          is_query_active :: boolean(),
          has_active_local_jsx_ui :: boolean()
        ) :: boolean()
  def queue_ready_to_process?(is_query_active, has_active_local_jsx_ui) do
    not is_query_active and not has_active_local_jsx_ui
  end

  # ---------------------------------------------------------------------------
  # useDeferredHookMessages — deferred hook-generated messages
  # ---------------------------------------------------------------------------

  @type deferred_message :: %{
          content: String.t(),
          source: atom()
        }

  @doc """
  Flushes any deferred hook messages accumulated during the current render/turn.
  Returns `{messages, new_empty_buffer}`.

  Replaces: useDeferredHookMessages.ts
  """
  @spec flush_deferred_messages(buffer :: [deferred_message()]) ::
          {[deferred_message()], []}
  def flush_deferred_messages(buffer), do: {buffer, []}

  @doc """
  Appends a message to the deferred buffer.
  """
  @spec defer_message(buffer :: [deferred_message()], msg :: deferred_message()) ::
          [deferred_message()]
  def defer_message(buffer, msg), do: [msg | buffer]

  # ---------------------------------------------------------------------------
  # useMailboxBridge — incoming SDK message polling
  # ---------------------------------------------------------------------------

  @doc """
  Polls the session mailbox. If a message is waiting and the session is not
  loading, delivers it via `submit_fn`.

  Returns `:delivered | :skipped | :empty`.

  Replaces: useMailboxBridge.ts
  """
  @spec poll_mailbox(
          session_id :: String.t(),
          is_loading :: boolean(),
          submit_fn :: (String.t() -> boolean())
        ) :: :delivered | :skipped | :empty
  def poll_mailbox(session_id, is_loading, submit_fn) do
    case ClaudeCode.Bridge.Mailbox.poll(session_id) do
      nil ->
        :empty

      _msg when is_loading ->
        :skipped

      %{content: content} ->
        if submit_fn.(content), do: :delivered, else: :skipped
    end
  end

  # ---------------------------------------------------------------------------
  # useCancelRequest — abort current in-flight request
  # ---------------------------------------------------------------------------

  @doc """
  Cancels the active API request for the session.

  Replaces: useCancelRequest.ts
  """
  @spec cancel_request(session_id :: String.t()) :: :ok | {:error, :no_active_request}
  def cancel_request(session_id) do
    case Store.get_state(session_id) do
      %{abort_ref: ref} when not is_nil(ref) ->
        ClaudeCode.Session.cancel_request(session_id)
        :ok

      _ ->
        {:error, :no_active_request}
    end
  end

  # ---------------------------------------------------------------------------
  # useNotifyAfterTimeout — desktop notification on idle
  # ---------------------------------------------------------------------------

  @doc """
  Determines whether a desktop notification should be sent.
  Returns true when the process has been idle beyond `threshold_ms`.

  Replaces: shouldNotify() from useNotifyAfterTimeout.ts
  """
  @spec should_notify?(
          last_interaction_ms :: integer(),
          threshold_ms :: non_neg_integer()
        ) :: boolean()
  def should_notify?(last_interaction_ms, threshold_ms \\ @interaction_threshold_ms) do
    Mix.env() != :test and
      System.monotonic_time(:millisecond) - last_interaction_ms >= threshold_ms
  end

  @doc """
  Schedules a desktop notification after `timeout_ms` if the session is still idle.

  Replaces: useNotifyAfterTimeout.ts (timer logic)
  """
  @spec schedule_idle_notification(
          message :: String.t(),
          timeout_ms :: non_neg_integer()
        ) :: reference()
  def schedule_idle_notification(message, timeout_ms) do
    Process.send_after(self(), {:idle_notification, message}, timeout_ms)
  end

  # ---------------------------------------------------------------------------
  # usePrStatus — GitHub PR review status polling
  # ---------------------------------------------------------------------------

  @type pr_status :: %{
          number: integer() | nil,
          url: String.t() | nil,
          review_state: map() | nil,
          last_updated: integer()
        }

  @doc """
  Returns initial PR status state.

  Replaces: INITIAL_STATE from usePrStatus.ts
  """
  @spec initial_pr_status() :: pr_status()
  def initial_pr_status do
    %{number: nil, url: nil, review_state: nil, last_updated: 0}
  end

  @doc """
  Schedules the next PR status poll. Skips if the session has been idle
  longer than the stop threshold.

  Replaces: useEffect poll loop from usePrStatus.ts
  """
  @spec schedule_pr_poll(
          last_interaction_ms :: integer(),
          last_fetch_ms :: integer()
        ) :: {:ok, reference()} | {:stop, :idle_too_long}
  def schedule_pr_poll(last_interaction_ms, last_fetch_ms) do
    idle_ms = System.monotonic_time(:millisecond) - last_interaction_ms

    if idle_ms >= @pr_idle_stop_ms do
      {:stop, :idle_too_long}
    else
      now = System.monotonic_time(:millisecond)
      elapsed_since_last = now - last_fetch_ms
      delay = max(0, @pr_poll_interval_ms - elapsed_since_last)
      ref = Process.send_after(self(), :pr_status_poll, delay)
      {:ok, ref}
    end
  end

  @doc """
  Fetches the current PR status. If the fetch takes longer than
  `@pr_slow_threshold_ms`, disables future polling.

  Returns `{:ok, status}` or `{:error, :too_slow | reason}`.

  Replaces: fetchPrStatus() call from usePrStatus.ts
  """
  @spec fetch_pr_status() :: {:ok, map()} | {:error, term()}
  def fetch_pr_status do
    start_ms = System.monotonic_time(:millisecond)

    case ClaudeCode.Utils.GhPrStatus.fetch_pr_status() do
      {:ok, status} ->
        elapsed = System.monotonic_time(:millisecond) - start_ms

        if elapsed >= @pr_slow_threshold_ms do
          Logger.warn("PR status fetch too slow (#{elapsed}ms), disabling polling")
          {:error, :too_slow}
        else
          {:ok, status}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
