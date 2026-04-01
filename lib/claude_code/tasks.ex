defmodule ClaudeCode.Tasks do
  @moduledoc """
  Task registry — maps task types to their implementation modules.

  Ported from: src/tasks.ts

  `getAllTasks()` / `getTaskByType()` in the TypeScript source serve as
  the single point that lists every concrete task implementation. This module
  mirrors that registry pattern.

  ## Registered tasks

  | Module                                | Type                    |
  |---------------------------------------|-------------------------|
  | `ClaudeCode.Tasks.LocalShellTask`     | `:local_bash`           |
  | `ClaudeCode.Tasks.LocalAgentTask`     | `:local_agent`          |
  | `ClaudeCode.Tasks.RemoteAgentTask`    | `:remote_agent`         |
  | `ClaudeCode.Tasks.DreamTask`          | `:dream`                |
  | `ClaudeCode.Tasks.InProcessTeammateTask` | `:in_process_teammate` |

  Feature-flagged tasks (`:local_workflow`, `:monitor_mcp`) are included only
  when the corresponding feature flag is enabled (see `all_tasks/0`).

  ## Usage

      # All registered task modules
      modules = ClaudeCode.Tasks.all_tasks()

      # Resolve by type atom
      {:ok, module} = ClaudeCode.Tasks.get_task_by_type(:local_bash)
      {:error, :not_found} = ClaudeCode.Tasks.get_task_by_type(:unknown)
  """

  alias ClaudeCode.Features

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns the list of all registered task implementation modules.

  Feature-flagged tasks are included when the corresponding flag is enabled:
  * `:local_workflow` — requires `Features.enabled?(:workflow_scripts)`
  * `:monitor_mcp`   — requires `Features.enabled?(:monitor_tool)`
  """
  @spec all_tasks() :: [module()]
  def all_tasks do
    base = [
      ClaudeCode.Tasks.LocalShellTask,
      ClaudeCode.Tasks.LocalAgentTask,
      ClaudeCode.Tasks.RemoteAgentTask,
      ClaudeCode.Tasks.DreamTask,
      ClaudeCode.Tasks.InProcessTeammateTask
    ]

    base
    |> maybe_add(workflow_task(), Features.enabled?(:workflow_scripts))
    |> maybe_add(monitor_task(), Features.enabled?(:monitor_tool))
  end

  @doc """
  Finds the task module registered for `type`.

  Returns `{:ok, module}` when found, `{:error, :not_found}` otherwise.

  ## Examples

      iex> ClaudeCode.Tasks.get_task_by_type(:local_bash)
      {:ok, ClaudeCode.Tasks.LocalShellTask}

      iex> ClaudeCode.Tasks.get_task_by_type(:unknown)
      {:error, :not_found}
  """
  @spec get_task_by_type(ClaudeCode.Task.task_type() | atom()) ::
          {:ok, module()} | {:error, :not_found}
  def get_task_by_type(type) do
    case Enum.find(all_tasks(), &(&1.type() == type)) do
      nil -> {:error, :not_found}
      mod -> {:ok, mod}
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Feature-flagged task modules are wrapped in functions so the atoms are
  # only emitted (and their modules only loaded) when the flag is on.

  defp workflow_task do
    # ClaudeCode.Tasks.LocalWorkflowTask is conditionally compiled.
    # Use Code.ensure_loaded? so a missing module doesn't crash.
    if Code.ensure_loaded?(ClaudeCode.Tasks.LocalWorkflowTask) do
      ClaudeCode.Tasks.LocalWorkflowTask
    end
  end

  defp monitor_task do
    if Code.ensure_loaded?(ClaudeCode.Tasks.MonitorMcpTask) do
      ClaudeCode.Tasks.MonitorMcpTask
    end
  end

  defp maybe_add(list, nil, _), do: list
  defp maybe_add(list, _module, false), do: list
  defp maybe_add(list, module, true), do: list ++ [module]
end
