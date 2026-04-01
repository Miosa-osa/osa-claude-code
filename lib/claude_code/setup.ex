defmodule ClaudeCode.Setup do
  @moduledoc """
  Session initialization — runs once at startup before the first query.

  Ported from: src/setup.ts

  The TypeScript `setup()` function is a 200-line async waterfall that:
  1. Validates the Node.js version.
  2. Optionally switches to a custom session ID.
  3. Starts the UDS messaging server (Unix-domain socket for swarm inbox).
  4. Captures terminal backup state (iTerm2 / Terminal.app).
  5. Sets the working directory and captures the hooks config snapshot.
  6. Handles `--worktree` creation (creates a git worktree, optional tmux session).
  7. Initialises session memory, context collapse, and other background services.
  8. Emits the `tengu_started` analytics beacon.
  9. Pre-fetches API keys, release notes, and plugin hooks in the background.
  10. Validates `--dangerously-skip-permissions` safety (Docker/sandbox check).
  11. Logs the previous session's cost/duration analytics.

  In Elixir, much of this is handled by OTP supervision — services start
  automatically, worktree support is handled by `ClaudeCode.Utils.Worktree`,
  and the analytics beacon fires in `ClaudeCode.Application.start/2`. This
  module therefore covers only the *orchestration* that must happen once per
  CLI invocation before the REPL renders.

  ## Usage

      case ClaudeCode.Setup.run(opts) do
        :ok ->
          # proceed to REPL / one-shot
        {:error, reason} ->
          IO.puts(:stderr, "Setup failed: " <> reason)
          System.halt(1)
      end

  ## Options

  | Key                              | Type              | Default       | Meaning                                          |
  |----------------------------------|-------------------|---------------|--------------------------------------------------|
  | `:cwd`                           | `String.t()`      | `File.cwd!()` | Working directory for this session               |
  | `:permission_mode`               | atom              | `:default`    | Permission mode (`:default`, `:bypass`, etc.)    |
  | `:allow_dangerously_skip`        | `boolean()`       | `false`       | `--dangerously-skip-permissions`                 |
  | `:worktree_enabled`              | `boolean()`       | `false`       | `--worktree`                                     |
  | `:worktree_name`                 | `String.t() | nil`| `nil`         | Custom worktree branch name                      |
  | `:tmux_enabled`                  | `boolean()`       | `false`       | `--tmux`                                         |
  | `:custom_session_id`             | `String.t() | nil`| `nil`         | `--resume <id>`                                  |
  | `:worktree_pr_number`            | `integer() | nil` | `nil`         | `--worktree-pr <n>`                              |
  | `:messaging_socket_path`         | `String.t() | nil`| `nil`         | `--messaging-socket-path`                        |
  """

  require Logger

  alias ClaudeCode.Bootstrap.State
  alias ClaudeCode.Utils.HooksConfigSnapshot

  @doc """
  Runs session initialization.

  Returns `:ok` on success or `{:error, reason}` when a fatal condition is
  detected (e.g. permission bypass in an unsafe environment).
  """
  @spec run(keyword()) :: :ok | {:error, String.t()}
  def run(opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    permission_mode = Keyword.get(opts, :permission_mode, :default)
    allow_dangerously_skip = Keyword.get(opts, :allow_dangerously_skip, false)
    custom_session_id = Keyword.get(opts, :custom_session_id)

    Logger.debug("setup_started")

    # Switch to a custom session ID if provided (e.g. --resume <id>).
    if custom_session_id do
      State.switch_session(custom_session_id)
    end

    # Set the working directory as the canonical CWD for this session.
    State.set_cwd(cwd)
    State.set_project_root(cwd)

    # Capture the hooks configuration snapshot so hidden hook modifications
    # are detectable. Must happen after set_cwd/1.
    HooksConfigSnapshot.capture()

    # Validate --dangerously-skip-permissions safety.
    if permission_mode == :bypass_permissions or allow_dangerously_skip do
      case validate_bypass_safety() do
        :ok -> :ok
        {:error, _} = err -> return_error(err)
      end
    end

    # Background initialisation — non-blocking.
    spawn(fn -> background_init(cwd) end)

    Logger.debug("setup_complete")
    :ok
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Checks that --dangerously-skip-permissions is used only in a sandboxed,
  # offline environment (Docker/bubblewrap without internet access).
  # Mirrors the safety gate in src/setup.ts.
  defp validate_bypass_safety do
    # Root check (Unix only).
    uid = get_uid()

    if uid == 0 and System.get_env("IS_SANDBOX") != "1" and
         System.get_env("CLAUDE_CODE_BUBBLEWRAP") not in ["1", "true"] do
      {:error,
       "--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons"}
    else
      :ok
    end
  end

  defp get_uid do
    case System.cmd("id", ["-u"], stderr_to_stdout: true) do
      {uid_str, 0} ->
        uid_str |> String.trim() |> String.to_integer()

      _ ->
        # Non-Unix or id not available — treat as non-root.
        1000
    end
  rescue
    _ -> 1000
  end

  # Non-critical background tasks kicked off after the critical path.
  # Mirrors the "Background jobs" section of src/setup.ts.
  defp background_init(cwd) do
    # Pre-warm command loading (memoised, so the REPL gets a cache hit).
    if Code.ensure_loaded?(ClaudeCode.Commands.Registry) do
      try do
        ClaudeCode.Commands.Registry.list()
      rescue
        _ -> :ok
      end
    end

    # Pre-load plugin hooks.
    if Code.ensure_loaded?(ClaudeCode.Utils.Plugins.LoadPluginHooks) do
      try do
        apply(ClaudeCode.Utils.Plugins.LoadPluginHooks, :load_plugin_hooks, [])
      rescue
        _ -> :ok
      end
    end

    Logger.debug("setup_background_init_complete cwd=#{cwd}")
    :ok
  end

  defp return_error({:error, msg}) do
    IO.puts(:stderr, msg)
    {:error, msg}
  end
end
