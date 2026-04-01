defmodule ClaudeCode.Utils.Hooks.RegisterSkillHooks do
  @moduledoc """
  Register hooks from a skill's frontmatter as session hooks.

  Ported from: src/utils/hooks/registerSkillHooks.ts

  Skill hooks are session-scoped and persist for the duration of the session.
  If a hook has `once: true`, it is automatically removed after its first
  successful execution via an `on_hook_success` callback.

  ## Usage

  ```elixir
  RegisterSkillHooks.register(
    set_app_state,
    session_id,
    hooks_settings,
    "my-skill",
    "/path/to/.claude/skills/my-skill"   # skill_root (optional)
  )
  ```
  """

  require Logger

  alias ClaudeCode.Utils.Hooks.SessionHooks

  # All recognised hook event names.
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
  Registers hooks from a skill's frontmatter as session hooks.

  ## Parameters

  - `set_app_state` — function to update app state.
  - `session_id` — the current session ID.
  - `hooks` — the hooks settings map from the skill's frontmatter.
  - `skill_name` — the name of the skill (for logging).
  - `skill_root` — the base directory of the skill (for `CLAUDE_PLUGIN_ROOT`
    env var); optional.
  """
  @spec register(function(), String.t(), map(), String.t(), String.t() | nil) :: :ok
  def register(set_app_state, session_id, hooks, skill_name, skill_root \\ nil) do
    registered_count =
      Enum.reduce(@hook_events, 0, fn event_name, count ->
        matchers = Map.get(hooks, event_name) || Map.get(hooks, String.to_atom(event_name))

        if is_nil(matchers) do
          count
        else
          Enum.reduce(matchers, count, fn matcher, inner_count ->
            hooks_array = Map.get(matcher, :hooks) || Map.get(matcher, "hooks") || []
            matcher_str = Map.get(matcher, :matcher) || Map.get(matcher, "matcher") || ""

            Enum.reduce(hooks_array, inner_count, fn hook, cnt ->
              # For once: true hooks, use on_hook_success callback to remove after execution
              on_hook_success =
                if Map.get(hook, :once) || Map.get(hook, "once") do
                  fn ->
                    Logger.debug("Removing one-shot hook for event #{event_name} in skill '#{skill_name}'")
                    SessionHooks.remove_session_hook(set_app_state, session_id, event_name, hook)
                  end
                else
                  nil
                end

              SessionHooks.add_session_hook(
                set_app_state,
                session_id,
                event_name,
                matcher_str,
                hook,
                on_hook_success,
                skill_root
              )

              cnt + 1
            end)
          end)
        end
      end)

    if registered_count > 0 do
      Logger.debug("Registered #{registered_count} hooks from skill '#{skill_name}'")
    end

    :ok
  end
end
