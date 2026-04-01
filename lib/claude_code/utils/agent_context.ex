defmodule ClaudeCode.Utils.AgentContext do
  @moduledoc """
  Agent context tracking for analytics attribution using process dictionary.

  Ported from: src/utils/agentContext.ts

  ## Overview

  Provides a way to track agent identity across async operations without
  parameter drilling.  Supports two agent types:

    1. **Subagents** (Agent tool) — Run in-process for quick, delegated tasks.
       Context: `t:subagent_context/0` with `agent_type: :subagent`.

    2. **In-process teammates** — Part of a swarm with team coordination.
       Context: `t:teammate_agent_context/0` with `agent_type: :teammate`.

  In Elixir the context is stored in the process dictionary of the calling
  process.  For concurrent agents running in separate processes each process
  carries its own isolated context, mirroring the AsyncLocalStorage isolation
  in the TypeScript implementation.

  ## Usage

      # Set context before spawning work
      ClaudeCode.Utils.AgentContext.run_with_agent_context(ctx, fn ->
        # All calls within this function (and spawned tasks) can read the context
        ClaudeCode.Utils.AgentContext.get_agent_context()
      end)
  """

  @context_key :__claude_agent_context__

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @typedoc "Context for Agent-tool subagents."
  @type subagent_context :: %{
          agent_id: String.t(),
          parent_session_id: String.t() | nil,
          agent_type: :subagent,
          subagent_name: String.t() | nil,
          is_built_in: boolean() | nil,
          invoking_request_id: String.t() | nil,
          invocation_kind: :spawn | :resume | nil,
          invocation_emitted: boolean()
        }

  @typedoc "Context for in-process swarm teammates."
  @type teammate_agent_context :: %{
          agent_id: String.t(),
          agent_name: String.t(),
          team_name: String.t(),
          agent_color: String.t() | nil,
          plan_mode_required: boolean(),
          parent_session_id: String.t(),
          is_team_lead: boolean(),
          agent_type: :teammate,
          invoking_request_id: String.t() | nil,
          invocation_kind: :spawn | :resume | nil,
          invocation_emitted: boolean()
        }

  @typedoc "Discriminated union for agent context."
  @type agent_context :: subagent_context() | teammate_agent_context()

  # ---------------------------------------------------------------------------
  # Context access
  # ---------------------------------------------------------------------------

  @doc """
  Returns the current agent context, or `nil` if not running within one.

  Use `is_subagent_context/1` or `is_teammate_agent_context/1` to narrow
  the type after this call.
  """
  @spec get_agent_context() :: agent_context() | nil
  def get_agent_context do
    Process.get(@context_key)
  end

  @doc """
  Runs `fun` with `context` set as the agent context for the current process.

  The context is restored to its previous value after `fun` returns (even if
  it raises).
  """
  @spec run_with_agent_context(agent_context(), (-> result)) :: result when result: term()
  def run_with_agent_context(context, fun) do
    previous = Process.get(@context_key)
    Process.put(@context_key, context)

    try do
      fun.()
    after
      if previous do
        Process.put(@context_key, previous)
      else
        Process.delete(@context_key)
      end
    end
  end

  @doc """
  Sets the agent context for the current process without a scope function.

  Prefer `run_with_agent_context/2` when possible to ensure proper cleanup.
  """
  @spec set_agent_context(agent_context()) :: :ok
  def set_agent_context(context) do
    Process.put(@context_key, context)
    :ok
  end

  @doc """
  Clears the agent context for the current process.
  """
  @spec clear_agent_context() :: :ok
  def clear_agent_context do
    Process.delete(@context_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Type guards
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when `context` is a subagent context.
  """
  @spec is_subagent_context(agent_context() | nil) :: boolean()
  def is_subagent_context(%{agent_type: :subagent}), do: true
  def is_subagent_context(_), do: false

  @doc """
  Returns true when `context` is a teammate agent context.

  Only returns true when agent swarms are enabled (checked via the
  `CLAUDE_CODE_AGENT_SWARMS_ENABLED` environment variable).
  """
  @spec is_teammate_agent_context(agent_context() | nil) :: boolean()
  def is_teammate_agent_context(%{agent_type: :teammate}) do
    agent_swarms_enabled?()
  end

  def is_teammate_agent_context(_), do: false

  # ---------------------------------------------------------------------------
  # Analytics helpers
  # ---------------------------------------------------------------------------

  @doc """
  Returns the subagent name suitable for analytics logging.

  Returns the agent type name for built-in agents, `"user-defined"` for
  custom agents, or `nil` when not in a subagent context.
  """
  @spec get_subagent_log_name() :: String.t() | nil
  def get_subagent_log_name do
    context = get_agent_context()

    if is_subagent_context(context) and context[:subagent_name] do
      if context[:is_built_in], do: context.subagent_name, else: "user-defined"
    else
      nil
    end
  end

  @doc """
  Returns the invoking request id for the current agent context — once per
  invocation.

  Returns the id on the first call after a spawn/resume, then `nil` until
  the next boundary.  Also `nil` on the main thread or when the spawn path
  had no request id.
  """
  @spec consume_invoking_request_id() ::
          %{invoking_request_id: String.t(), invocation_kind: :spawn | :resume | nil} | nil
  def consume_invoking_request_id do
    context = get_agent_context()

    cond do
      is_nil(context) -> nil
      is_nil(context[:invoking_request_id]) -> nil
      Map.get(context, :invocation_emitted, false) -> nil
      true ->
        # Mark emitted in process dictionary
        updated = Map.put(context, :invocation_emitted, true)
        Process.put(@context_key, updated)

        %{
          invoking_request_id: context.invoking_request_id,
          invocation_kind: context[:invocation_kind]
        }
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec agent_swarms_enabled?() :: boolean()
  defp agent_swarms_enabled? do
    case System.get_env("CLAUDE_CODE_AGENT_SWARMS_ENABLED") do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      _ -> true
    end
  end
end
