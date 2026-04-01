defmodule ClaudeCode.Constants.Tools do
  @moduledoc """
  Tool-name groupings that govern which tools are available to different
  agent types.

  Tool name strings are defined in their respective tool modules and aliased
  here. Because Elixir does not have conditional compile-time `feature` flags,
  the feature-gated additions (WORKFLOW_SCRIPTS, AGENT_TRIGGERS) are driven by
  application environment at runtime.

  Ported from: src/constants/tools.ts
  """

  # ── Individual tool-name constants ────────────────────────────────────
  # These mirror the `*_TOOL_NAME` exports from each TS tool module.

  def task_output_tool_name, do: "task_output"
  def exit_plan_mode_v2_tool_name, do: "exit_plan_mode"
  def enter_plan_mode_tool_name, do: "enter_plan_mode"
  def agent_tool_name, do: "agent"
  def ask_user_question_tool_name, do: "ask_user_question"
  def task_stop_tool_name, do: "task_stop"
  def file_read_tool_name, do: "read"
  def web_search_tool_name, do: "web_search"
  def todo_write_tool_name, do: "todo_write"
  def grep_tool_name, do: "grep"
  def web_fetch_tool_name, do: "web_fetch"
  def glob_tool_name, do: "glob"
  def file_edit_tool_name, do: "edit"
  def file_write_tool_name, do: "write"
  def notebook_edit_tool_name, do: "notebook_edit"
  def skill_tool_name, do: "skill"
  def send_message_tool_name, do: "send_message"
  def task_create_tool_name, do: "task_create"
  def task_get_tool_name, do: "task_get"
  def task_list_tool_name, do: "task_list"
  def task_update_tool_name, do: "task_update"
  def tool_search_tool_name, do: "tool_search"
  def synthetic_output_tool_name, do: "synthetic_output"
  def enter_worktree_tool_name, do: "enter_worktree"
  def exit_worktree_tool_name, do: "exit_worktree"
  def workflow_tool_name, do: "workflow"
  def cron_create_tool_name, do: "cron_create"
  def cron_delete_tool_name, do: "cron_delete"
  def cron_list_tool_name, do: "cron_list"

  # Shell tool names (bash, shell)
  @shell_tool_names ["bash", "shell"]
  def shell_tool_names, do: @shell_tool_names

  # ── Tool sets ──────────────────────────────────────────────────────────

  @doc """
  Tools that are disallowed for all async agents.

  When `USER_TYPE=ant`, AgentTool is permitted (enables nested agents).
  When the `WORKFLOW_SCRIPTS` feature flag is set, WorkflowTool is blocked
  to prevent recursive workflow execution inside subagents.
  """
  @spec all_agent_disallowed_tools() :: MapSet.t(String.t())
  def all_agent_disallowed_tools do
    base = [
      task_output_tool_name(),
      exit_plan_mode_v2_tool_name(),
      enter_plan_mode_tool_name(),
      ask_user_question_tool_name(),
      task_stop_tool_name()
    ]

    agent_tools =
      if System.get_env("USER_TYPE") == "ant", do: [], else: [agent_tool_name()]

    workflow_tools =
      if workflow_scripts_enabled?(), do: [workflow_tool_name()], else: []

    MapSet.new(base ++ agent_tools ++ workflow_tools)
  end

  @doc """
  Additional tools disallowed for custom agents (superset of
  `all_agent_disallowed_tools/0`).
  """
  @spec custom_agent_disallowed_tools() :: MapSet.t(String.t())
  def custom_agent_disallowed_tools do
    all_agent_disallowed_tools()
  end

  @doc """
  Tools available to async agents.
  """
  @spec async_agent_allowed_tools() :: MapSet.t(String.t())
  def async_agent_allowed_tools do
    MapSet.new(
      [
        file_read_tool_name(),
        web_search_tool_name(),
        todo_write_tool_name(),
        grep_tool_name(),
        web_fetch_tool_name(),
        glob_tool_name(),
        file_edit_tool_name(),
        file_write_tool_name(),
        notebook_edit_tool_name(),
        skill_tool_name(),
        synthetic_output_tool_name(),
        tool_search_tool_name(),
        enter_worktree_tool_name(),
        exit_worktree_tool_name()
      ] ++ shell_tool_names()
    )
  end

  @doc """
  Tools allowed only for in-process teammates (not general async agents).

  When the `AGENT_TRIGGERS` feature flag is enabled, cron tools are also
  included.
  """
  @spec in_process_teammate_allowed_tools() :: MapSet.t(String.t())
  def in_process_teammate_allowed_tools do
    base = [
      task_create_tool_name(),
      task_get_tool_name(),
      task_list_tool_name(),
      task_update_tool_name(),
      send_message_tool_name()
    ]

    cron_tools =
      if agent_triggers_enabled?() do
        [cron_create_tool_name(), cron_delete_tool_name(), cron_list_tool_name()]
      else
        []
      end

    MapSet.new(base ++ cron_tools)
  end

  # ── Feature flags ──────────────────────────────────────────────────────

  defp workflow_scripts_enabled? do
    System.get_env("WORKFLOW_SCRIPTS") in ["1", "true", "yes"]
  end

  defp agent_triggers_enabled? do
    System.get_env("AGENT_TRIGGERS") in ["1", "true", "yes"]
  end
end
