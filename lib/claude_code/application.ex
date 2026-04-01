defmodule ClaudeCode.Application do
  @moduledoc """
  ClaudeCode OTP Application.

  Supervision tree:
  - Repo (SQLite for sessions/memory)
  - PubSub (event bus)
  - State.Store (global app state)
  - CostTracker (token/cost accumulation)
  - Services.Analytics (event logging with pluggable sinks)
  - Services.PolicyLimits (org-level policy restriction cache)
  - ToolRegistry (available tools)
  - Permissions.Server (permission rules engine)
  - MCP.Supervisor (DynamicSupervisor for MCP client processes)
  - MCP.Manager (MCP server lifecycle manager)
  - Tasks.Supervisor (background async tasks)
  - Agent.Supervisor (sub-agent management)
  - Session.Supervisor (active query sessions)
  - Services.TeamMemorySync.Watcher (background team memory sync)
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Database
      ClaudeCode.Repo,

      # Event bus
      {Phoenix.PubSub, name: ClaudeCode.PubSub},

      # Core state
      ClaudeCode.State.Store,
      ClaudeCode.CostTracker,

      # Analytics event logging service (queue-before-sink, Datadog integration)
      ClaudeCode.Services.Analytics,

      # Org-level policy restriction cache (HIPAA / enterprise policy limits)
      ClaudeCode.Services.PolicyLimits,

      # Registries
      {Registry, keys: :unique, name: ClaudeCode.SessionRegistry},
      {Registry, keys: :unique, name: ClaudeCode.AgentRegistry},

      # Permission engine
      ClaudeCode.Permissions.Server,

      # Tool registry
      ClaudeCode.ToolRegistry,

      # MCP DynamicSupervisor for individual client processes
      {DynamicSupervisor, name: ClaudeCode.MCP.Supervisor, strategy: :one_for_one},

      # MCP lifecycle manager — must start after MCP.Supervisor
      ClaudeCode.MCP.Manager,

      # Background tasks
      {Task.Supervisor, name: ClaudeCode.Tasks.Supervisor},

      # Sub-agent supervisor
      {DynamicSupervisor, name: ClaudeCode.Agent.Supervisor, strategy: :one_for_one},

      # Session supervisor
      {DynamicSupervisor, name: ClaudeCode.Session.Supervisor, strategy: :one_for_one},

      # Background team memory file watcher and sync service
      # (Note: the GenServer is the Watcher submodule; TeamMemorySync itself is a plain module)
      ClaudeCode.Services.TeamMemorySync.Watcher
    ]

    opts = [strategy: :one_for_one, name: ClaudeCode.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
