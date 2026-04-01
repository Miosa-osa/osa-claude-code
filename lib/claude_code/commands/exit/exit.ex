defmodule ClaudeCode.Commands.Exit do
  @moduledoc """
  Exit command — terminates the REPL session.

  Ported from: src/commands/exit/exit.tsx

  The TS source has two special behaviours:
  1. Inside a `claude --bg` tmux background session, `/exit` detaches the
     tmux client instead of killing the REPL (so `claude attach` can
     reconnect later).
  2. Inside a worktree session, an `ExitFlow` component is shown to let the
     user clean up or keep the worktree before exiting.

  Otherwise it picks a random goodbye message, signals "done", and initiates
  a graceful shutdown.

  Aliases: `quit`
  """

  @goodbye_messages ["Goodbye!", "See ya!", "Bye!", "Catch you later!"]

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "exit"
  def aliases, do: ["quit"]
  def description, do: "Exit the REPL"
  def immediate?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Goodbye message
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Return a random goodbye message."
  @spec goodbye_message() :: String.t()
  def goodbye_message do
    Enum.random(@goodbye_messages)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Handle the `/exit` command.

  `opts` keys:
  - `:bg_session?`      — true if running inside a background tmux session
  - `:worktree_session` — non-nil string if running inside a worktree session

  Returns:
  - `{:detach, nil}` — for bg sessions (caller should run `tmux detach-client`)
  - `{:worktree_exit, session}` — user should confirm cleanup
  - `{:exit, message}` — normal exit with goodbye message
  """
  @spec run(keyword()) :: {:detach, nil} | {:worktree_exit, String.t()} | {:exit, String.t()}
  def run(opts \\ []) do
    bg_session? = Keyword.get(opts, :bg_session?, is_bg_session?())
    worktree_session = Keyword.get(opts, :worktree_session, current_worktree_session())

    cond do
      bg_session? ->
        {:detach, nil}

      worktree_session != nil ->
        {:worktree_exit, worktree_session}

      true ->
        {:exit, goodbye_message()}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Session detection
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Return true if running inside a background Claude tmux session."
  @spec is_bg_session?() :: boolean()
  def is_bg_session? do
    # Background sessions set CLAUDE_BG_SESSION=1 in the tmux environment.
    System.get_env("CLAUDE_BG_SESSION") in ["1", "true"]
  end

  @doc "Return the worktree session name if active, or nil."
  @spec current_worktree_session() :: String.t() | nil
  def current_worktree_session do
    System.get_env("CLAUDE_WORKTREE_SESSION")
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Tmux integration
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Detach the current tmux client (non-blocking; returns immediately)."
  @spec tmux_detach() :: :ok | {:error, String.t()}
  def tmux_detach do
    case System.cmd("tmux", ["detach-client"], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, code} -> {:error, "tmux detach failed (#{code}): #{output}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Graceful shutdown
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Initiate a graceful application shutdown with exit code 0."
  @spec graceful_shutdown() :: no_return()
  def graceful_shutdown do
    System.stop(0)
  end
end
