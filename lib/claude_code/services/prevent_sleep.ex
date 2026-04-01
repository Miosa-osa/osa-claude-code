defmodule ClaudeCode.Services.PreventSleep do
  @moduledoc """
  Prevents macOS from sleeping while Claude is processing.

  Uses the built-in `caffeinate` command to create an idle-sleep power
  assertion. The caffeinate process is spawned with a 5-minute timeout and
  periodically restarted (every 4 minutes) to maintain continuous sleep
  prevention with self-healing behaviour.

  ## Self-healing

  Because `caffeinate` is spawned with `-t 300` (5 minutes) it
  will automatically exit after the timeout even if the Elixir VM is killed
  with SIGKILL (which does not run cleanup handlers). The 4-minute restart
  interval ensures the assertion is refreshed well before the 5-minute
  timeout.

  ## Reference counting

  Multiple callers can request sleep prevention independently. The sleep
  assertion is active as long as the reference count is above zero.

      # Start preventing sleep
      PreventSleep.start()

      # ... do work ...

      # Done — allow sleep if no other callers are active
      PreventSleep.stop()

  ## Platform

  This service is a no-op on Linux and Windows; `caffeinate` is only
  available on macOS.

  Ported from: src/services/preventSleep.ts
  """

  use GenServer

  require Logger

  # Caffeinate timeout in seconds. Process auto-exits after this duration.
  @caffeinate_timeout_seconds 300

  # Restart interval — restart caffeinate before it expires.
  # 4 minutes gives plenty of buffer before the 5-minute timeout.
  @restart_interval_ms 4 * 60 * 1000

  # ── Types ─────────────────────────────────────────────────────────────────

  @type state :: %{
          ref_count: non_neg_integer(),
          caffeinate_port: port() | nil,
          restart_timer: reference() | nil
        }

  # ── Client API ──────────────────────────────────────────────────────────

  @doc """
  Start the `PreventSleep` GenServer (usually under a supervisor).
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Increment the reference count and start sleep prevention if needed.

  No-op on non-macOS platforms.
  """
  @spec start() :: :ok
  def start do
    if macos?() do
      GenServer.cast(__MODULE__, :start)
    else
      :ok
    end
  end

  @doc """
  Decrement the reference count. Allows sleep when the count reaches zero.

  No-op on non-macOS platforms.
  """
  @spec stop() :: :ok
  def stop do
    if macos?() do
      GenServer.cast(__MODULE__, :stop)
    else
      :ok
    end
  end

  @doc """
  Force-stop sleep prevention regardless of the reference count.

  Used during graceful shutdown.
  """
  @spec force_stop() :: :ok
  def force_stop do
    if macos?() do
      GenServer.cast(__MODULE__, :force_stop)
    else
      :ok
    end
  end

  @doc """
  Return the current reference count (for testing).
  """
  @spec ref_count() :: non_neg_integer()
  def ref_count do
    GenServer.call(__MODULE__, :ref_count)
  end

  # ── GenServer callbacks ───────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    state = %{
      ref_count: 0,
      caffeinate_port: nil,
      restart_timer: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_cast(:start, state) do
    state = %{state | ref_count: state.ref_count + 1}

    state =
      if state.ref_count == 1 do
        state
        |> spawn_caffeinate()
        |> schedule_restart()
      else
        state
      end

    {:noreply, state}
  end

  def handle_cast(:stop, state) do
    new_count = max(0, state.ref_count - 1)
    state = %{state | ref_count: new_count}

    state =
      if new_count == 0 do
        state
        |> cancel_restart_timer()
        |> kill_caffeinate()
      else
        state
      end

    {:noreply, state}
  end

  def handle_cast(:force_stop, state) do
    state =
      state
      |> Map.put(:ref_count, 0)
      |> cancel_restart_timer()
      |> kill_caffeinate()

    {:noreply, state}
  end

  @impl true
  def handle_call(:ref_count, _from, state) do
    {:reply, state.ref_count, state}
  end

  @impl true
  def handle_info(:restart_caffeinate, state) do
    if state.ref_count > 0 do
      Logger.debug("[PreventSleep] Restarting caffeinate to maintain sleep prevention")

      state =
        state
        |> kill_caffeinate()
        |> spawn_caffeinate()
        |> schedule_restart()

      {:noreply, state}
    else
      {:noreply, %{state | restart_timer: nil}}
    end
  end

  # Handle unexpected port messages (caffeinate exiting early)
  def handle_info({port, {:exit_status, _}}, %{caffeinate_port: port} = state) do
    Logger.debug("[PreventSleep] caffeinate exited unexpectedly")
    {:noreply, %{state | caffeinate_port: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    kill_caffeinate(state)
    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp macos? do
    :os.type() == {:unix, :darwin}
  end

  defp spawn_caffeinate(%{caffeinate_port: nil} = state) do
    try do
      # -i: Create an assertion to prevent idle sleep (least aggressive — display can still sleep)
      # -t: Timeout in seconds — caffeinate exits automatically (self-healing on SIGKILL)
      port =
        Port.open(
          {:spawn_executable, System.find_executable("caffeinate") || "/usr/bin/caffeinate"},
          [
            :binary,
            :exit_status,
            args: ["-i", "-t", to_string(@caffeinate_timeout_seconds)]
          ]
        )

      Logger.debug("[PreventSleep] Started caffeinate (port=#{inspect(port)})")
      %{state | caffeinate_port: port}
    rescue
      e ->
        Logger.debug("[PreventSleep] Failed to spawn caffeinate: #{Exception.message(e)}")
        %{state | caffeinate_port: nil}
    end
  end

  defp spawn_caffeinate(state), do: state

  defp kill_caffeinate(%{caffeinate_port: nil} = state), do: state

  defp kill_caffeinate(%{caffeinate_port: port} = state) do
    try do
      Port.close(port)
    rescue
      _ -> :ok
    end

    Logger.debug("[PreventSleep] Stopped caffeinate, allowing sleep")
    %{state | caffeinate_port: nil}
  end

  defp schedule_restart(%{restart_timer: nil} = state) do
    ref = Process.send_after(self(), :restart_caffeinate, @restart_interval_ms)
    %{state | restart_timer: ref}
  end

  defp schedule_restart(state), do: state

  defp cancel_restart_timer(%{restart_timer: nil} = state), do: state

  defp cancel_restart_timer(%{restart_timer: ref} = state) do
    Process.cancel_timer(ref)
    %{state | restart_timer: nil}
  end
end
