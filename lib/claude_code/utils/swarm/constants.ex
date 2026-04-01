defmodule ClaudeCode.Utils.Swarm.Constants do
  @moduledoc """
  Swarm-wide constants and socket-name helpers.

  Ported from: src/utils/swarm/constants.ts
  """

  @team_lead_name "team-lead"
  @swarm_session_name "claude-swarm"
  @swarm_view_window_name "swarm-view"
  @tmux_command "tmux"
  @hidden_session_name "claude-hidden"

  @teammate_command_env_var "CLAUDE_CODE_TEAMMATE_COMMAND"
  @teammate_color_env_var "CLAUDE_CODE_AGENT_COLOR"
  @plan_mode_required_env_var "CLAUDE_CODE_PLAN_MODE_REQUIRED"

  @doc "The reserved name used by the team leader."
  @spec team_lead_name() :: String.t()
  def team_lead_name, do: @team_lead_name

  @doc "The default tmux session name for swarm sessions."
  @spec swarm_session_name() :: String.t()
  def swarm_session_name, do: @swarm_session_name

  @doc "The tmux window name used for the swarm view."
  @spec swarm_view_window_name() :: String.t()
  def swarm_view_window_name, do: @swarm_view_window_name

  @doc "The tmux binary name."
  @spec tmux_command() :: String.t()
  def tmux_command, do: @tmux_command

  @doc "The tmux session name for hidden panes."
  @spec hidden_session_name() :: String.t()
  def hidden_session_name, do: @hidden_session_name

  @doc "Env var that overrides the command used to spawn teammate instances."
  @spec teammate_command_env_var() :: String.t()
  def teammate_command_env_var, do: @teammate_command_env_var

  @doc "Env var indicating this instance's assigned color."
  @spec teammate_color_env_var() :: String.t()
  def teammate_color_env_var, do: @teammate_color_env_var

  @doc "Env var that, when set to 'true', requires plan mode before implementation."
  @spec plan_mode_required_env_var() :: String.t()
  def plan_mode_required_env_var, do: @plan_mode_required_env_var

  @doc """
  Returns a unique socket name for external swarm sessions.

  Uses the OS PID to prevent conflicts between multiple Claude instances.
  """
  @spec swarm_socket_name() :: String.t()
  def swarm_socket_name do
    pid = System.get_env("BEAM_PID") || to_string(:os.getpid())
    "claude-swarm-#{pid}"
  end
end
