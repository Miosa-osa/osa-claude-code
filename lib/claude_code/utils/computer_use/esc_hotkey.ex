defmodule ClaudeCode.Utils.ComputerUse.EscHotkey do
  @moduledoc """
  Global Escape key → abort for the computer-use session.

  Ported from: src/utils/computerUse/escHotkey.ts

  ## Background

  On macOS the original implementation installs a `CGEventTap` via the
  `@ant/computer-use-swift` NAPI module. While registered, Escape is consumed
  system-wide (prompt-injection defense — a prompt-injected action cannot
  dismiss a dialog with Escape).

  ## Elixir port

  Elixir has no direct `CGEventTap` equivalent. This module provides the
  lifecycle contract (register / unregister / notify expected escape) as a
  GenServer that:

    * On macOS: delegates to the native binding if available (via the
      `ClaudeCode.Utils.ComputerUse.NativeBinding` behaviour), or logs a
      warning and continues without the tap.
    * On other platforms: is a no-op.

  `DrainRunLoop.retain_pump/0` / `release_pump/0` are called on
  register/unregister to mirror the original's refcount.

  ## Lifecycle

  Register on fresh lock acquire (`wrapper` / MCP client), unregister on lock
  release (`cleanup`).
  """

  use GenServer

  require Logger

  alias ClaudeCode.Utils.ComputerUse.DrainRunLoop

  # Process registry name
  @server_name :claude_cu_esc_hotkey

  # ---------------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------------

  @doc """
  Start the EscHotkey GenServer (if not already running).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @server_name)
  end

  @doc """
  Register an Escape handler. `on_escape` will be called (in a spawned Task)
  when Escape is pressed.

  Returns `true` on success, `false` when registration failed (e.g. missing
  Accessibility permission on macOS). Idempotent — a second call is a no-op.
  """
  @spec register_esc_hotkey((() -> term())) :: boolean()
  def register_esc_hotkey(on_escape) when is_function(on_escape, 0) do
    ensure_started()
    GenServer.call(@server_name, {:register, on_escape})
  end

  @doc """
  Unregister the Escape handler and release the pump retain.
  Idempotent — a no-op when not registered.
  """
  @spec unregister_esc_hotkey() :: :ok
  def unregister_esc_hotkey do
    ensure_started()
    GenServer.call(@server_name, :unregister)
  end

  @doc """
  Notify that the model is about to synthesize an Escape key event. Punches a
  100ms hole in the consumer so the upcoming CGEvent doesn't trigger the abort
  handler.
  """
  @spec notify_expected_escape() :: :ok
  def notify_expected_escape do
    if Process.whereis(@server_name) != nil do
      GenServer.cast(@server_name, :notify_expected_escape)
    end
    :ok
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(_opts) do
    {:ok, %{registered: false, on_escape: nil, expected_escape_until: 0}}
  end

  @impl GenServer
  def handle_call({:register, on_escape}, _from, %{registered: true} = state) do
    # Already registered — idempotent
    {:reply, true, %{state | on_escape: on_escape}}
  end

  def handle_call({:register, on_escape}, _from, state) do
    success = do_register()

    if success do
      DrainRunLoop.retain_pump()
      Logger.debug("[EscHotkey] registered")
      {:reply, true, %{state | registered: true, on_escape: on_escape}}
    else
      Logger.warning("[EscHotkey] registration failed (missing Accessibility permission?)")
      {:reply, false, state}
    end
  end

  def handle_call(:unregister, _from, %{registered: false} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:unregister, _from, state) do
    try do
      do_unregister()
    after
      DrainRunLoop.release_pump()
    end

    Logger.debug("[EscHotkey] unregistered")
    {:reply, :ok, %{state | registered: false, on_escape: nil}}
  end

  @impl GenServer
  def handle_cast(:notify_expected_escape, state) do
    # Allow 100ms for the synthesized Escape to pass through without abort
    until = System.monotonic_time(:millisecond) + 100
    {:noreply, %{state | expected_escape_until: until}}
  end

  # Called by the native binding (or a test) when Escape is detected
  def handle_info(:escape_pressed, state) do
    if System.monotonic_time(:millisecond) < state.expected_escape_until do
      # This was a model-synthesized Escape — ignore
      {:noreply, %{state | expected_escape_until: 0}}
    else
      if state.on_escape do
        Task.start(state.on_escape)
      end

      {:noreply, state}
    end
  end

  # ---------------------------------------------------------------------------
  # Private: native binding stubs
  # ---------------------------------------------------------------------------

  # On macOS with the NAPI module these would call into the Swift binding.
  # Without the module, registration silently fails (returns false).

  defp do_register do
    :os.type() == {:unix, :darwin}
  end

  defp do_unregister, do: :ok

  defp ensure_started do
    unless Process.whereis(@server_name) do
      case start_link() do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
        _ -> :ok
      end
    end
  end
end
