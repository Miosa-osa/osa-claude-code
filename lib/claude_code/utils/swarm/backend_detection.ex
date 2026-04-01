defmodule ClaudeCode.Utils.Swarm.BackendDetection do
  @moduledoc """
  Environment detection for swarm pane backends.

  Ported from: src/utils/swarm/backends/detection.ts

  Detects whether the current process is running:
  - Inside a tmux session (`TMUX` env var set at startup)
  - Inside iTerm2 (`TERM_PROGRAM=iTerm.app` or `ITERM_SESSION_ID` present)
  - With the `it2` CLI tool available

  All results are cached after first call since the environment does not
  change during a process lifetime.
  """

  require Logger

  # Capture at module compile/load time — set once and never changed
  @original_tmux System.get_env("TMUX")
  @original_tmux_pane System.get_env("TMUX_PANE")

  @ets_table :claude_backend_detection_cache

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Synchronous check: is this process running inside a tmux session?

  Uses the `TMUX` environment variable captured at startup.
  """
  @spec is_inside_tmux?() :: boolean()
  def is_inside_tmux?, do: !is_nil(@original_tmux)

  @doc """
  Async-style check (returns immediately, same logic as sync version).
  """
  @spec is_inside_tmux_async() :: boolean()
  def is_inside_tmux_async, do: is_inside_tmux?()

  @doc """
  Return the leader's tmux pane ID captured at startup, or nil.
  """
  @spec get_leader_pane_id() :: String.t() | nil
  def get_leader_pane_id, do: @original_tmux_pane

  @doc """
  Check if tmux is available on the system (installed and in PATH).
  Result is cached after the first call.
  """
  @spec is_tmux_available?() :: boolean()
  def is_tmux_available? do
    cached_or_compute(:tmux_available, fn ->
      case System.find_executable("tmux") do
        nil -> false
        _ -> match?({_, 0}, System.cmd("tmux", ["-V"], stderr_to_stdout: true))
      end
    end)
  end

  @doc """
  Check if this process is running inside iTerm2.

  Uses `TERM_PROGRAM` and `ITERM_SESSION_ID` env vars.  Result is cached.
  """
  @spec is_in_iterm2?() :: boolean()
  def is_in_iterm2? do
    cached_or_compute(:in_iterm2, fn ->
      System.get_env("TERM_PROGRAM") == "iTerm.app" ||
        !is_nil(System.get_env("ITERM_SESSION_ID"))
    end)
  end

  @doc """
  The `it2` CLI command name.
  """
  @spec it2_command() :: String.t()
  def it2_command, do: "it2"

  @doc """
  Check if the `it2` CLI tool is available and can reach the iTerm2 Python API.

  Uses `it2 session list` (not `--version`) because `--version` succeeds even
  when the Python API is disabled — which would cause `session split` to fail.
  Result is cached.
  """
  @spec is_it2_cli_available?() :: boolean()
  def is_it2_cli_available? do
    cached_or_compute(:it2_available, fn ->
      case System.find_executable(it2_command()) do
        nil ->
          false

        _ ->
          match?({_, 0}, System.cmd(it2_command(), ["session", "list"], stderr_to_stdout: true))
      end
    end)
  end

  @doc "Reset all cached detection results. Used for testing."
  @spec reset_detection_cache() :: :ok
  def reset_detection_cache do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp cached_or_compute(key, compute_fn) do
    ensure_table()

    case :ets.lookup(@ets_table, key) do
      [{_, value}] ->
        value

      [] ->
        value = compute_fn.()
        :ets.insert(@ets_table, {key, value})
        value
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
end
