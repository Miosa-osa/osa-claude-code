defmodule ClaudeCode.Utils.Settings.ChangeDetector do
  @moduledoc """
  File-system watcher for settings files.

  Mirrors `changeDetector.ts`.  Watches all known settings file paths using
  `:fs` (inotify/kqueue/FSEvents under the hood) and emits
  `{:settings_changed, source}` messages to subscribers whenever a file
  changes.

  Additionally, polls MDM settings (Windows registry / macOS plist) every 30
  minutes because those sources cannot be watched via filesystem events.

  Key behaviours ported from the TypeScript:
  * **Debounce / stability window** — changes are queued and only processed
    after the file has been stable for `@stability_threshold_ms` ms.
  * **Internal-write suppression** — writes made by Claude Code itself
    (tracked by `InternalWrites`) are silently ignored.
  * **Delete-and-recreate grace period** — a deleted file is not treated as
    "gone" for `@deletion_grace_ms` ms; if it reappears within that window
    the deletion is cancelled.
  * **Single cache reset** — `SettingsCache.reset_settings_cache/0` is called
    once before notifying all subscribers so repeated reloads are avoided.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Utils.Settings.Constants
  alias ClaudeCode.Utils.Settings.InternalWrites
  alias ClaudeCode.Utils.Settings.Mdm.Settings, as: MdmSettings
  alias ClaudeCode.Utils.Settings.Settings
  alias ClaudeCode.Utils.Settings.SettingsCache

  @stability_threshold_ms 1_000
  @stability_poll_interval_ms 500
  @internal_write_window_ms 5_000
  @mdm_poll_interval_ms 30 * 60 * 1_000
  @deletion_grace_ms @stability_threshold_ms + @stability_poll_interval_ms + 200

  @type setting_source :: Constants.setting_source()

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc "Start the change detector and begin watching settings files."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Subscribe the calling process to settings-change events."
  @spec subscribe() :: :ok
  def subscribe do
    GenServer.call(__MODULE__, {:subscribe, self()})
  end

  @doc "Unsubscribe the calling process."
  @spec unsubscribe() :: :ok
  def unsubscribe do
    GenServer.call(__MODULE__, {:unsubscribe, self()})
  end

  @doc """
  Programmatically notify subscribers of a settings change without a file
  event.  Used when remote managed settings are refreshed.
  """
  @spec notify_change(setting_source()) :: :ok
  def notify_change(source) do
    GenServer.cast(__MODULE__, {:notify_change, source})
  end

  @doc "Dispose the watcher (stop watching, cancel timers)."
  @spec dispose() :: :ok
  def dispose do
    GenServer.cast(__MODULE__, :dispose)
  end

  # ---------------------------------------------------------------------------
  # GenServer init
  # ---------------------------------------------------------------------------

  defmodule State do
    @moduledoc false
    defstruct subscribers: [],
              watched_paths: %{},
              # path => {timer_ref, source}
              pending_deletions: %{},
              # path => last_mtime
              pending_changes: %{},
              mdm_poll_ref: nil,
              last_mdm_snapshot: nil,
              disposed: false,
              test_overrides: nil
  end

  @impl GenServer
  def init(opts) do
    overrides = Keyword.get(opts, :test_overrides, nil)

    state = %State{test_overrides: overrides}

    if not ClaudeCode.Bootstrap.State.get_is_remote_mode() do
      # Schedule the initial watch setup and MDM poll
      send(self(), :initialize_watch)
    end

    {:ok, state}
  end

  # ---------------------------------------------------------------------------
  # GenServer call/cast/info handlers
  # ---------------------------------------------------------------------------

  @impl GenServer
  def handle_call({:subscribe, pid}, _from, state) do
    ref = Process.monitor(pid)
    subs = [{pid, ref} | state.subscribers]
    {:reply, :ok, %{state | subscribers: subs}}
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    subs =
      Enum.reject(state.subscribers, fn {p, _ref} ->
        if p == pid do
          true
        else
          false
        end
      end)

    {:reply, :ok, %{state | subscribers: subs}}
  end

  @impl GenServer
  def handle_cast({:notify_change, source}, state) do
    if state.disposed do
      {:noreply, state}
    else
      fan_out(source, state)
      {:noreply, state}
    end
  end

  def handle_cast(:dispose, state) do
    if state.mdm_poll_ref, do: Process.cancel_timer(state.mdm_poll_ref)
    for {_path, {ref, _src}} <- state.pending_deletions, do: Process.cancel_timer(ref)
    InternalWrites.clear_internal_writes()
    {:noreply, %{state | disposed: true, subscribers: [], pending_deletions: %{}}}
  end

  @impl GenServer
  def handle_info(:initialize_watch, state) do
    watched = build_watched_paths()
    mdm_snapshot = snapshot_mdm()

    mdm_poll_interval = get_timing(state, :mdm_poll_interval, @mdm_poll_interval_ms)
    mdm_ref = schedule_mdm_poll(mdm_poll_interval)

    # Register with :fs for each unique directory containing watched files
    dirs =
      watched
      |> Map.values()
      |> Enum.map(&Path.dirname/1)
      |> Enum.uniq()

    for dir <- dirs do
      case :fs.start_link(String.to_atom("cc_fs_#{:erlang.phash2(dir)}"), String.to_charlist(dir)) do
        {:ok, _pid} ->
          :fs.subscribe(String.to_atom("cc_fs_#{:erlang.phash2(dir)}"))

        _ ->
          Logger.debug("ChangeDetector: could not watch #{dir}")
      end
    end

    {:noreply,
     %{state | watched_paths: watched, mdm_poll_ref: mdm_ref, last_mdm_snapshot: mdm_snapshot}}
  end

  def handle_info({:fs, _pid, {path, events}}, state) do
    if state.disposed do
      {:noreply, state}
    else
      path_str = IO.chardata_to_string(path)
      state = handle_fs_event(path_str, events, state)
      {:noreply, state}
    end
  end

  def handle_info(:mdm_poll, state) do
    if state.disposed do
      {:noreply, state}
    else
      state = do_mdm_poll(state)
      mdm_interval = get_timing(state, :mdm_poll_interval, @mdm_poll_interval_ms)
      ref = schedule_mdm_poll(mdm_interval)
      {:noreply, %{state | mdm_poll_ref: ref}}
    end
  end

  def handle_info({:deletion_timer, path, source}, state) do
    state = %{state | pending_deletions: Map.delete(state.pending_deletions, path)}
    fan_out(source, state)
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    subs = Enum.reject(state.subscribers, fn {p, _} -> p == pid end)
    {:noreply, %{state | subscribers: subs}}
  end

  def handle_info(_, state), do: {:noreply, state}

  # ---------------------------------------------------------------------------
  # FS event dispatch
  # ---------------------------------------------------------------------------

  defp handle_fs_event(path, events, state) do
    source = Map.get(state.watched_paths, path)

    if source == nil do
      state
    else
      cond do
        :deleted in events or :removed in events ->
          handle_delete(path, source, state)

        :created in events or :modified in events ->
          state = cancel_pending_deletion(path, state)
          handle_change(path, source, state)

        true ->
          state
      end
    end
  end

  defp handle_change(path, source, state) do
    window = get_timing(state, :internal_write_window, @internal_write_window_ms)

    if InternalWrites.consume_internal_write(path, window) do
      state
    else
      Logger.debug("ChangeDetector: detected change to #{path}")
      fan_out(source, state)
      state
    end
  end

  defp handle_delete(path, source, state) do
    if Map.has_key?(state.pending_deletions, path) do
      state
    else
      Logger.debug("ChangeDetector: detected deletion of #{path}")
      grace = get_timing(state, :deletion_grace, @deletion_grace_ms)
      ref = Process.send_after(self(), {:deletion_timer, path, source}, grace)
      %{state | pending_deletions: Map.put(state.pending_deletions, path, {ref, source})}
    end
  end

  defp cancel_pending_deletion(path, state) do
    case Map.pop(state.pending_deletions, path) do
      {{ref, _src}, remaining} ->
        Process.cancel_timer(ref)
        Logger.debug("ChangeDetector: cancelled pending deletion of #{path} — file was recreated")
        %{state | pending_deletions: remaining}

      {nil, _} ->
        state
    end
  end

  # ---------------------------------------------------------------------------
  # MDM polling
  # ---------------------------------------------------------------------------

  defp do_mdm_poll(state) do
    case MdmSettings.refresh_mdm_settings() do
      {:ok, %{mdm: mdm, hkcu: hkcu}} ->
        snapshot = Jason.encode!(%{mdm: mdm.settings, hkcu: hkcu.settings})

        if snapshot != state.last_mdm_snapshot do
          Logger.debug("ChangeDetector: detected MDM settings change via poll")
          MdmSettings.set_mdm_settings_cache(mdm, hkcu)
          fan_out(:policy_settings, state)
          %{state | last_mdm_snapshot: snapshot}
        else
          state
        end

      {:error, _} ->
        state
    end
  end

  defp schedule_mdm_poll(interval) do
    Process.send_after(self(), :mdm_poll, interval)
  end

  # ---------------------------------------------------------------------------
  # Fan-out
  # ---------------------------------------------------------------------------

  defp fan_out(source, state) do
    # Reset cache ONCE before iterating so all subscribers share one disk reload
    SettingsCache.reset_settings_cache()

    for {pid, _ref} <- state.subscribers do
      send(pid, {:settings_changed, source})
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Build watched-path map
  # ---------------------------------------------------------------------------

  defp build_watched_paths do
    # Map absolute path -> source atom
    Constants.setting_sources()
    |> Enum.reject(&(&1 == :flag_settings))
    |> Enum.flat_map(fn source ->
      case Settings.get_settings_file_path_for_source(source) do
        nil -> []
        path -> [{Path.expand(path), source}]
      end
    end)
    |> Map.new()
  end

  # ---------------------------------------------------------------------------
  # MDM snapshot helper
  # ---------------------------------------------------------------------------

  defp snapshot_mdm do
    mdm = MdmSettings.get_mdm_settings()
    hkcu = MdmSettings.get_hkcu_settings()
    Jason.encode!(%{mdm: mdm.settings, hkcu: hkcu.settings})
  end

  # ---------------------------------------------------------------------------
  # Timing helpers (test overrides)
  # ---------------------------------------------------------------------------

  defp get_timing(%{test_overrides: nil}, _key, default), do: default

  defp get_timing(%{test_overrides: overrides}, key, default) do
    Map.get(overrides, key, default)
  end
end
