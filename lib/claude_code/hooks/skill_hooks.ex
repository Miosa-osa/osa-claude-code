defmodule ClaudeCode.Hooks.SkillHooks do
  @moduledoc """
  Skill improvement, survey, and feedback hooks.

  Ports the following TypeScript hooks:
  - useSkillImprovementSurvey.ts — skill improvement feedback survey state
  - useSkillsChange.ts — skill file watcher + command refresh (see also ToolHooks)

  Note: The skill file watching logic is covered in `ClaudeCode.Hooks.ToolHooks.refresh_commands_on_skill_change/1`.
  This module focuses on the in-session survey and skill update application.

  In Elixir:
  - Survey state is held in AppState under `:skill_improvement`
  - Survey responses are processed via `ClaudeCode.Utils.Hooks.SkillImprovement`
  - Analytics events follow the same pattern as the TypeScript version
  """

  require Logger

  alias ClaudeCode.State.Store

  # ---------------------------------------------------------------------------
  # useSkillImprovementSurvey — skill improvement feedback
  # ---------------------------------------------------------------------------

  @type skill_update :: %{
          path: String.t(),
          action: :add | :modify | :delete,
          content: String.t() | nil
        }

  @type skill_improvement_suggestion :: %{
          skill_name: String.t(),
          updates: [skill_update()]
        }

  @type survey_state :: %{
          is_open: boolean(),
          suggestion: skill_improvement_suggestion() | nil
        }

  @doc """
  Returns initial survey state.

  Replaces: initial state in useSkillImprovementSurvey.ts
  """
  @spec initial_survey_state() :: survey_state()
  def initial_survey_state do
    %{is_open: false, suggestion: nil}
  end

  @doc """
  Opens the survey when a new skill improvement suggestion arrives in AppState.
  Should be called whenever the `:skill_improvement` field in AppState changes.

  Returns updated state.

  Replaces: useEffect watching `suggestion` in useSkillImprovementSurvey.ts
  """
  @spec handle_suggestion_update(
          survey_state :: survey_state(),
          new_suggestion :: skill_improvement_suggestion() | nil
        ) :: survey_state()
  def handle_suggestion_update(state, nil), do: state

  def handle_suggestion_update(%{is_open: false} = state, suggestion) do
    ClaudeCode.Services.Analytics.log_event("tengu_skill_improvement_survey_shown", %{
      skill_name: suggestion.skill_name
    })

    %{state | is_open: true, suggestion: suggestion}
  end

  def handle_suggestion_update(state, _suggestion), do: state

  @doc """
  Handles the user's survey response selection.

  - `:accept` — applies the skill updates, injects a system message
  - `:reject` — dismisses without applying
  - `:snooze` — dismisses, reschedules for later

  Returns `{new_survey_state, system_message | nil}`.

  Replaces: handleSelect() from useSkillImprovementSurvey.ts
  """
  @spec handle_survey_select(
          session_id :: String.t(),
          state :: survey_state(),
          response :: :accept | :reject | :snooze
        ) :: {survey_state(), map() | nil}
  def handle_survey_select(session_id, %{suggestion: suggestion} = state, :accept)
      when not is_nil(suggestion) do
    result = ClaudeCode.Utils.Hooks.SkillImprovement.apply_skill_improvement(
      session_id,
      suggestion
    )

    system_message =
      case result do
        {:ok, message_text} ->
          ClaudeCode.Utils.Messages.create_system_message(message_text)

        {:error, _} ->
          nil
      end

    ClaudeCode.Services.Analytics.log_event("tengu_skill_improvement_survey_response", %{
      response: "accept",
      skill_name: suggestion.skill_name
    })

    # Clear from AppState
    Store.update_state(session_id, fn s ->
      put_in(s, [:skill_improvement, :suggestion], nil)
    end)

    {%{state | is_open: false}, system_message}
  end

  def handle_survey_select(session_id, %{suggestion: suggestion} = state, response)
      when response in [:reject, :snooze] do
    if suggestion do
      ClaudeCode.Services.Analytics.log_event("tengu_skill_improvement_survey_response", %{
        response: Atom.to_string(response),
        skill_name: suggestion.skill_name
      })

      # Clear from AppState
      Store.update_state(session_id, fn s ->
        put_in(s, [:skill_improvement, :suggestion], nil)
      end)
    end

    {%{state | is_open: false}, nil}
  end

  def handle_survey_select(_session_id, state, _response), do: {state, nil}
end
