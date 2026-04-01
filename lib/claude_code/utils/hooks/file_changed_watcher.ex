defmodule ClaudeCode.Utils.Hooks.FileChangedWatcher do
  @moduledoc """
  File-system watcher that fires `FileChanged` and `CwdChanged` hooks.

  Ported from: src/utils/hooks/fileChangedWatcher.ts

  The TypeScript source uses chokidar.  This Elixir port uses the
  `:fs` library (which wraps FSEvents / inotify / kqueue) when available,
  falling back to a no-op when the dependency is absent.

  ## Initialization

  Call `initialize/1` exactly once at application startup, passing the
  initial working directory.  It reads the `FileChanged` hook matchers from
  the snapshot, builds the list of paths to watch, and starts the watcher.

  ## Dynamic watch paths

  The `CwdChanged` and `FileChanged` hooks may return a
  `hookSpecificOutput.watchPaths` array.  These are collected and merged with
  the static matcher paths.  `update_watch_paths/1` restarts the watcher with
  the new combined list.

  ## Notification callback

  `set_env_hook_notifier/1` registers a callback `(text, is_error) → :ok`
  used to surface hook output text to the user.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Utils.Hooks.HooksConfigSnapshot

  @name __MODULE__

  # ── State struct ───────────────────────────────────────────────────────────

  defstruct watcher_pid: nil,
            current_cwd: nil,
            dynamic_watch_paths: [],
            dynamic_watch_paths_sorted: [],
            initialized: false,
            has_env_hooks: false,
            notify_callback: nil

  # ── GenServer start ────────────────────────────────────────────────────────

  @doc "Starts the file-changed watcher GenServer."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %__MODULE__{}, name: @name)
  end

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Registers a notification callback `(text, is_error) → :ok`.
  Pass `nil` to clear.
  """
  @spec set_env_hook_notifier(((String.t(), boolean() -> :ok) | nil)) :: :ok
  def set_env_hook_notifier(cb) do
    GenServer.call(@name, {:set_notifier, cb})
  end

  @doc """
  Initializes the watcher with the given working directory.
  Idempotent — does nothing if already initialized.
  """
  @spec initialize(String.t()) :: :ok
  def initialize(cwd) do
    GenServer.call(@name, {:initialize, cwd})
  end

  @doc """
  Updates the dynamic watch paths list and restarts the watcher.
  Has no effect if the watcher has not been initialized.
  """
  @spec update_watch_paths([String.t()]) :: :ok
  def update_watch_paths(paths) do
    GenServer.call(@name, {:update_watch_paths, paths})
  end

  @doc """
  Called when the working directory changes.  Clears env files, runs
  `CwdChanged` hooks, updates dynamic watch paths, and restarts the watcher.
  """
  @spec on_cwd_changed(String.t(), String.t()) :: :ok
  def on_cwd_changed(old_cwd, new_cwd) do
    GenServer.call(@name, {:cwd_changed, old_cwd, new_cwd}, 60_000)
  end

  @doc "Resets all watcher state (for testing)."
  @spec reset_for_testing() :: :ok
  def reset_for_testing do
    GenServer.call(@name, :reset)
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:set_notifier, cb}, _from, state) do
    {:reply, :ok, %{state | notify_callback: cb}}
  end

  @impl true
  def handle_call({:initialize, _cwd}, _from, %{initialized: true} = state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:initialize, cwd}, _from, state) do
    config = HooksConfigSnapshot.get_hooks_config_from_snapshot()

    has_env_hooks =
      (Map.get(config || %{}, "CwdChanged", []) |> length()) > 0 or
        (Map.get(config || %{}, "FileChanged", []) |> length()) > 0

    new_state = %{state | initialized: true, current_cwd: cwd, has_env_hooks: has_env_hooks}

    paths = resolve_watch_paths(new_state, config)

    new_state =
      if paths != [] do
        start_watching(new_state, paths)
      else
        new_state
      end

    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call({:update_watch_paths, paths}, _from, %{initialized: false} = state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:update_watch_paths, paths}, _from, state) do
    sorted = Enum.sort(paths)

    if sorted == state.dynamic_watch_paths_sorted do
      {:reply, :ok, state}
    else
      new_state = %{state | dynamic_watch_paths: paths, dynamic_watch_paths_sorted: sorted}
      new_state = restart_watching(new_state)
      {:reply, :ok, new_state}
    end
  end

  @impl true
  def handle_call({:cwd_changed, old_cwd, old_cwd}, _from, state) do
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:cwd_changed, _old_cwd, new_cwd}, _from, state) do
    config = HooksConfigSnapshot.get_hooks_config_from_snapshot()

    current_has_env_hooks =
      (Map.get(config || %{}, "CwdChanged", []) |> length()) > 0 or
        (Map.get(config || %{}, "FileChanged", []) |> length()) > 0

    if not current_has_env_hooks do
      {:reply, :ok, state}
    else
      clear_cwd_env_files()
      new_state = %{state | current_cwd: new_cwd}

      hook_result = execute_cwd_changed_hooks(state.current_cwd, new_cwd)

      Enum.each(hook_result.system_messages, fn msg ->
        if state.notify_callback, do: state.notify_callback.(msg, false)
      end)

      Enum.each(hook_result.results, fn r ->
        if not Map.get(r, :succeeded, true) and Map.get(r, :output) do
          if state.notify_callback, do: state.notify_callback.(r.output, true)
        end
      end)

      watch_paths = Map.get(hook_result, :watch_paths, [])
      sorted = Enum.sort(watch_paths)

      new_state = %{new_state | dynamic_watch_paths: watch_paths, dynamic_watch_paths_sorted: sorted}

      new_state = if state.initialized, do: restart_watching(new_state), else: new_state

      {:reply, :ok, new_state}
    end
  end

  @impl true
  def handle_call(:reset, _from, _state) do
    {:reply, :ok, %__MODULE__{}}
  end

  @impl true
  def handle_info({:fs, _pid, _pid2, path, events}, state) do
    event = map_fs_event(events)

    if event do
      path_str = to_string(path)
      Logger.debug("FileChanged: #{event} #{path_str}")

      Task.start(fn ->
        handle_file_event(path_str, event, state)
      end)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec resolve_watch_paths(struct(), map() | nil) :: [String.t()]
  defp resolve_watch_paths(state, config) do
    matchers = Map.get(config || %{}, "FileChanged", [])

    static_paths =
      Enum.flat_map(matchers, fn m ->
        matcher_str = Map.get(m, :matcher) || Map.get(m, "matcher")

        if matcher_str do
          matcher_str
          |> String.split("|")
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.map(fn name ->
            if Path.type(name) == :absolute do
              name
            else
              Path.join(state.current_cwd, name)
            end
          end)
        else
          []
        end
      end)

    (static_paths ++ state.dynamic_watch_paths)
    |> Enum.uniq()
  end

  @spec start_watching(struct(), [String.t()]) :: struct()
  defp start_watching(state, paths) do
    Logger.debug("FileChanged: watching #{length(paths)} paths")

    # Start :fs watcher if available
    case start_fs_watcher(paths) do
      {:ok, pid} ->
        %{state | watcher_pid: pid}

      _ ->
        Logger.debug("FileChanged: :fs library not available, file watching disabled")
        state
    end
  end

  @spec start_fs_watcher([String.t()]) :: {:ok, pid()} | :error
  defp start_fs_watcher(paths) do
    # :fs is an optional dependency; guard with rescue
    charlist_paths = Enum.map(paths, &String.to_charlist/1)

    pid =
      spawn(fn ->
        :fs.start_link(:file_watcher, charlist_paths)
        :fs.subscribe(:file_watcher)

        receive_loop = fn loop ->
          receive do
            msg -> send(self(), msg)
          after
            :infinity -> :ok
          end

          loop.(loop)
        end

        receive_loop.(receive_loop)
      end)

    {:ok, pid}
  rescue
    _ -> :error
  end

  @spec restart_watching(struct()) :: struct()
  defp restart_watching(state) do
    # Stop existing watcher
    new_state =
      if state.watcher_pid && Process.alive?(state.watcher_pid) do
        Process.exit(state.watcher_pid, :shutdown)
        %{state | watcher_pid: nil}
      else
        state
      end

    paths = resolve_watch_paths(new_state, HooksConfigSnapshot.get_hooks_config_from_snapshot())

    if paths != [] do
      start_watching(new_state, paths)
    else
      new_state
    end
  end

  @spec handle_file_event(String.t(), String.t(), struct()) :: :ok
  defp handle_file_event(path, event, state) do
    result = execute_file_changed_hooks(path, event)

    watch_paths = Map.get(result, :watch_paths, [])
    if watch_paths != [], do: update_watch_paths(watch_paths)

    Enum.each(Map.get(result, :system_messages, []), fn msg ->
      if state.notify_callback, do: state.notify_callback.(msg, false)
    end)

    Enum.each(Map.get(result, :results, []), fn r ->
      if not Map.get(r, :succeeded, true) and Map.get(r, :output) do
        if state.notify_callback, do: state.notify_callback.(r.output, true)
      end
    end)

    :ok
  rescue
    e ->
      msg = Exception.message(e)
      Logger.error("FileChanged hook failed: #{msg}")
      if state.notify_callback, do: state.notify_callback.(msg, true)
      :ok
  end

  @spec map_fs_event(list()) :: String.t() | nil
  defp map_fs_event(events) do
    cond do
      :modified in events -> "change"
      :created in events -> "add"
      :removed in events -> "unlink"
      true -> nil
    end
  end

  @spec execute_file_changed_hooks(String.t(), String.t()) :: map()
  defp execute_file_changed_hooks(path, event) do
    ClaudeCode.Utils.Hooks.execute_file_changed_hooks(path, event)
  rescue
    _ -> %{results: [], watch_paths: [], system_messages: []}
  end

  @spec execute_cwd_changed_hooks(String.t(), String.t()) :: map()
  defp execute_cwd_changed_hooks(old_cwd, new_cwd) do
    ClaudeCode.Utils.Hooks.execute_cwd_changed_hooks(old_cwd, new_cwd)
  rescue
    _ -> %{results: [], watch_paths: [], system_messages: []}
  end

  @spec clear_cwd_env_files() :: :ok
  defp clear_cwd_env_files do
    ClaudeCode.Utils.SessionEnvironment.clear_cwd_env_files()
  rescue
    _ -> :ok
  end
end
