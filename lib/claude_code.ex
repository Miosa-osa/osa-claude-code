defmodule ClaudeCode do
  @moduledoc """
  ClaudeCode — Elixir port of Anthropic's Claude Code CLI.

  A terminal-based AI coding agent that can understand codebases,
  edit files, run commands, and handle entire workflows.

  ## Architecture

  Built on OTP for fault-tolerant, concurrent agent orchestration:

  - `ClaudeCode.Query` — Core query loop (GenServer per session)
  - `ClaudeCode.Tool` — Tool behaviour and registry
  - `ClaudeCode.Services.API` — Anthropic API streaming client
  - `ClaudeCode.Services.MCP` — Model Context Protocol client
  - `ClaudeCode.Services.Compact` — Context window compaction
  - `ClaudeCode.Permissions` — Permission rules engine
  - `ClaudeCode.State` — Session state management
  - `ClaudeCode.Memory` — Persistent memory system
  - `ClaudeCode.Agent` — Sub-agent spawning and management
  """

  @version Mix.Project.config()[:version]

  def version, do: @version

  @doc "Start a new interactive session"
  def new_session(opts \\ []) do
    ClaudeCode.Session.start(opts)
  end

  @doc "Run a one-shot query (non-interactive)"
  def query(prompt, opts \\ []) do
    ClaudeCode.QueryEngine.run(prompt, opts)
  end

  @doc "Resume a previous session"
  def resume_session(session_id) do
    ClaudeCode.Session.resume(session_id)
  end
end
