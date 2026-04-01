defmodule ClaudeCode.Utils.Hooks.RegisterFrontmatterHooks do
  @moduledoc """
  Register hooks from agent or skill frontmatter as session-scoped hooks.

  Ported from: src/utils/hooks/registerFrontmatterHooks.ts

  Frontmatter hooks live in the `hooks:` YAML block of a skill or agent
  definition.  They are temporary, session-scoped, and cleaned up when the
  session/agent ends.

  ## Agent vs. skill semantics

  When `is_agent: true` is passed, any `Stop` hooks are transparently
  converted to `SubagentStop` hooks.  This is because when an agent finishes,
  the runtime fires `SubagentStop`, not `Stop`.

  ## Usage

  ```elixir
  RegisterFrontmatterHooks.register(
    set_app_state,
    session_id,
    hooks_settings,
    "agent 'my-agent'",
    true   # is_agent
  )
  ```
  """

  require Logger

  alias ClaudeCode.Utils.Hooks.SessionHooks

  # All recognised hook event names (mirrors HOOK_EVENTS in the TS source).
  @hook_events [
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "PermissionDenied",
    "Notification",
    "UserPromptSubmit",
    "SessionStart",
    "SessionEnd",
    "Stop",
    "StopFailure",
    "SubagentStart",
    "SubagentStop",
    "PreCompact",
    "PostCompact",
    "PermissionRequest",
    "Setup",
    "TeammateIdle",
    "TaskCreated",
    "TaskCompleted",
    "Elicitation",
    "ElicitationResult",
    "ConfigChange",
    "InstructionsLoaded",
    "WorktreeCreate",
    "WorktreeRemove",
    "CwdChanged",
    "FileChanged"
  ]

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Registers hooks from frontmatter (agent or skill) into session-scoped hooks.

  ## Parameters

  - `set_app_state` — function to update app state.
  - `session_id` — session/agent ID to scope the hooks.
  - `hooks` — the hooks settings map from frontmatter (event → matchers list).
  - `source_name` — human-readable name for logging (e.g. "agent 'my-agent'").
  - `is_agent` — when `true`, converts `Stop` hooks to `SubagentStop`.
  """
  @spec register(function(), String.t(), map(), String.t(), boolean()) :: :ok
  def register(set_app_state, session_id, hooks, source_name, is_agent \\ false) do
    if is_nil(hooks) or map_size(hooks) == 0 do
      :ok
    else
      hook_count =
        Enum.reduce(@hook_events, 0, fn event, count ->
          matchers = Map.get(hooks, event) || Map.get(hooks, String.to_atom(event))

          if is_nil(matchers) or matchers == [] do
            count
          else
            # For agents, convert Stop hooks to SubagentStop
            target_event =
              if is_agent and event == "Stop" do
                Logger.debug("Converting Stop hook to SubagentStop for #{source_name} (subagents trigger SubagentStop)")
                "SubagentStop"
              else
                event
              end

            Enum.reduce(matchers, count, fn matcher_config, inner_count ->
              matcher = Map.get(matcher_config, :matcher) || Map.get(matcher_config, "matcher") || ""
              hooks_array = Map.get(matcher_config, :hooks) || Map.get(matcher_config, "hooks") || []

              if hooks_array == [] do
                inner_count
              else
                Enum.reduce(hooks_array, inner_count, fn hook, cnt ->
                  SessionHooks.add_session_hook(set_app_state, session_id, target_event, matcher, hook)
                  cnt + 1
                end)
              end
            end)
          end
        end)

      if hook_count > 0 do
        Logger.debug("Registered #{hook_count} frontmatter hook(s) from #{source_name} for session #{session_id}")
      end

      :ok
    end
  end
end
