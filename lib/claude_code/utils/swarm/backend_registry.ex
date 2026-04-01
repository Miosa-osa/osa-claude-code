defmodule ClaudeCode.Utils.Swarm.BackendRegistry do
  @moduledoc """
  Backend detection and registry for swarm pane backends.

  Ported from: src/utils/swarm/backends/registry.ts

  ## Detection priority

  1. Inside tmux → always use `TmuxBackend`
  2. Inside iTerm2 with `it2` available → `ITermBackend`
  3. Inside iTerm2 without `it2`, tmux available → `TmuxBackend` (fallback,
     flag `needs_it2_setup: true`)
  4. Inside iTerm2, no `it2`, no tmux → error
  5. Not in tmux/iTerm2, tmux available → `TmuxBackend` (external session)
  6. No backend available → error with install instructions

  ## In-process mode

  `is_in_process_enabled?/0` returns true when:

  - Teammate mode is `:in_process` (explicit)
  - Teammate mode is `:auto` and neither tmux nor iTerm2 is available
  - `mark_in_process_fallback/0` has been called (spawn fell back to
    in-process because the pane backend was unavailable)

  Non-interactive sessions always use in-process mode.

  ## Caching

  Detection result is cached per-process after first call.
  `reset_backend_detection/0` clears the cache (used in tests).
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.BackendDetection
  alias ClaudeCode.Utils.Swarm.TeammateModeSnapshot

  @ets_table :claude_backend_registry_cache

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Detect and return the appropriate pane backend for this environment.

  Returns `{:ok, backend_module}` or `{:error, reason}`.
  The backend module is expected to implement the `PaneBackend` behaviour.
  """
  @spec detect_and_get_backend() ::
          {:ok, module()} | {:error, String.t()}
  def detect_and_get_backend do
    ensure_table()

    case :ets.lookup(@ets_table, :detection_result) do
      [{_, result}] ->
        Logger.debug("[BackendRegistry] Using cached backend: #{inspect(result.backend)}")
        {:ok, result.backend}

      [] ->
        do_detect()
    end
  end

  @doc """
  Return the cached detection result including metadata, or nil.
  """
  @spec get_cached_detection_result() :: map() | nil
  def get_cached_detection_result do
    ensure_table()

    case :ets.lookup(@ets_table, :detection_result) do
      [{_, result}] -> result
      [] -> nil
    end
  end

  @doc """
  Return the cached pane backend module, or nil.
  """
  @spec get_cached_backend() :: module() | nil
  def get_cached_backend do
    case get_cached_detection_result() do
      nil -> nil
      result -> result.backend
    end
  end

  @doc """
  Mark that a spawn fell back to in-process because no pane backend was available.
  After this, `is_in_process_enabled?/0` returns true.
  """
  @spec mark_in_process_fallback() :: :ok
  def mark_in_process_fallback do
    ensure_table()
    Logger.debug("[BackendRegistry] Marking in-process fallback as active")
    :ets.insert(@ets_table, {:in_process_fallback, true})
    :ok
  end

  @doc """
  Check whether in-process teammate execution is enabled for this session.
  """
  @spec is_in_process_enabled?() :: boolean()
  def is_in_process_enabled? do
    # Force in-process for non-interactive sessions
    if non_interactive_session?() do
      Logger.debug("[BackendRegistry] is_in_process_enabled?: true (non-interactive)")
      return_true()
    else
      mode = TeammateModeSnapshot.get()

      cond do
        mode == :in_process ->
          true

        mode == :tmux ->
          false

        # auto mode
        in_process_fallback_active?() ->
          Logger.debug(
            "[BackendRegistry] is_in_process_enabled?: true (fallback after pane unavailable)"
          )

          true

        true ->
          # Neither tmux nor iTerm2 → use in-process
          !BackendDetection.is_inside_tmux?() && !BackendDetection.is_in_iterm2?()
      end
    end
  end

  @doc """
  Return the resolved teammate mode: either `:in_process` or `:tmux`.
  Unlike `TeammateModeSnapshot.get/0`, this resolves `:auto`.
  """
  @spec get_resolved_teammate_mode() :: :in_process | :tmux
  def get_resolved_teammate_mode do
    if is_in_process_enabled?(), do: :in_process, else: :tmux
  end

  @doc "Reset all cached backend detection state. Used for testing."
  @spec reset_backend_detection() :: :ok
  def reset_backend_detection do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp do_detect do
    Logger.debug("[BackendRegistry] Starting backend detection...")

    inside_tmux = BackendDetection.is_inside_tmux?()
    in_iterm2 = BackendDetection.is_in_iterm2?()

    Logger.debug(
      "[BackendRegistry] Environment: inside_tmux=#{inside_tmux}, in_iterm2=#{in_iterm2}"
    )

    result = detect_priority(inside_tmux, in_iterm2)

    case result do
      {:ok, detection_result} ->
        ensure_table()
        :ets.insert(@ets_table, {:detection_result, detection_result})
        {:ok, detection_result.backend}

      {:error, _} = err ->
        err
    end
  end

  defp detect_priority(true, _in_iterm2) do
    # Priority 1: Inside tmux → always use tmux
    Logger.debug("[BackendRegistry] Selected: TmuxBackend (running inside tmux)")
    {:ok, %{backend: tmux_backend_module(), is_native: true, needs_it2_setup: false}}
  end

  defp detect_priority(false, true) do
    # Priority 2: In iTerm2
    prefer_tmux = Application.get_env(:claude_code, :prefer_tmux_over_iterm2, false)

    if prefer_tmux do
      Logger.debug("[BackendRegistry] User prefers tmux over iTerm2")
      detect_iterm2_fallback(true)
    else
      it2_available = BackendDetection.is_it2_cli_available?()
      Logger.debug("[BackendRegistry] iTerm2 detected, it2 CLI available: #{it2_available}")

      if it2_available do
        Logger.debug("[BackendRegistry] Selected: ITermBackend (native iTerm2 with it2 CLI)")
        {:ok, %{backend: iterm_backend_module(), is_native: true, needs_it2_setup: false}}
      else
        detect_iterm2_fallback(false)
      end
    end
  end

  defp detect_priority(false, false) do
    # Priority 3: External tmux session
    if BackendDetection.is_tmux_available?() do
      Logger.debug("[BackendRegistry] Selected: TmuxBackend (external session mode)")
      {:ok, %{backend: tmux_backend_module(), is_native: false, needs_it2_setup: false}}
    else
      Logger.debug("[BackendRegistry] ERROR: No pane backend available")
      {:error, tmux_install_instructions()}
    end
  end

  defp detect_iterm2_fallback(prefer_tmux) do
    if BackendDetection.is_tmux_available?() do
      Logger.debug("[BackendRegistry] Selected: TmuxBackend (fallback in iTerm2)")

      {:ok,
       %{
         backend: tmux_backend_module(),
         is_native: false,
         needs_it2_setup: !prefer_tmux
       }}
    else
      Logger.debug("[BackendRegistry] ERROR: iTerm2 detected but no it2 CLI and no tmux")
      {:error, "iTerm2 detected but it2 CLI not installed. Install it2 with: pip install it2"}
    end
  end

  defp in_process_fallback_active? do
    ensure_table()

    case :ets.lookup(@ets_table, :in_process_fallback) do
      [{_, true}] -> true
      _ -> false
    end
  end

  defp non_interactive_session? do
    Application.get_env(:claude_code, :non_interactive_session, false)
  end

  # Stub references to backend modules — the actual modules are implemented
  # in separate files.  Using module atoms avoids compile-time circular deps.
  defp tmux_backend_module, do: ClaudeCode.Utils.Swarm.Backends.TmuxBackend
  defp iterm_backend_module, do: ClaudeCode.Utils.Swarm.Backends.ITermBackend

  defp tmux_install_instructions do
    case :os.type() do
      {:unix, :darwin} ->
        "To use agent swarms, install tmux:\n  brew install tmux\nThen start a tmux session with: tmux new-session -s claude"

      {:unix, _} ->
        "To use agent swarms, install tmux:\n  sudo apt install tmux    # Ubuntu/Debian\n  sudo dnf install tmux    # Fedora/RHEL\nThen start a tmux session with: tmux new-session -s claude"

      {:win32, _} ->
        "To use agent swarms, you need tmux which requires WSL.\nInstall WSL first, then inside WSL run:\n  sudo apt install tmux\nThen start a tmux session with: tmux new-session -s claude"

      _ ->
        "To use agent swarms, install tmux using your system's package manager.\nThen start a tmux session with: tmux new-session -s claude"
    end
  end

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp return_true, do: true
end
