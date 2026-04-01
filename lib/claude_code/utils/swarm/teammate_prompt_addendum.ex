defmodule ClaudeCode.Utils.Swarm.TeammatePromptAddendum do
  @moduledoc """
  System prompt addendum appended for teammate instances.

  Ported from: src/utils/swarm/teammatePromptAddendum.ts

  This text is appended to the main agent system prompt when Claude Code
  is running as a swarm teammate.  It instructs the agent to use the
  `SendMessage` tool for all team communication.
  """

  @doc "Return the teammate system prompt addendum string."
  @spec teammate_system_prompt_addendum() :: String.t()
  def teammate_system_prompt_addendum do
    """

    # Agent Teammate Communication

    IMPORTANT: You are running as an agent in a team. To communicate with anyone on your team:
    - Use the SendMessage tool with `to: "<name>"` to send messages to specific teammates
    - Use the SendMessage tool with `to: "*"` sparingly for team-wide broadcasts

    Just writing a response in text is not visible to others on your team - you MUST use the SendMessage tool.

    The user interacts primarily with the team lead. Your work is coordinated through the task system and teammate messaging.
    """
  end
end
