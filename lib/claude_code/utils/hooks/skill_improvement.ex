defmodule ClaudeCode.Utils.Hooks.SkillImprovement do
  @moduledoc """
  Skill improvement detection using a post-sampling API query hook.

  Ported from: src/utils/hooks/skillImprovement.ts

  Every `TURN_BATCH_SIZE` (5) user messages in the `repl_main_thread` query
  source, a background query is made to a small/fast model to detect whether
  the user has expressed any preferences or corrections that should be
  permanently incorporated into the active project skill definition.

  If updates are found, they are stored in `app_state.skill_improvement` and
  can be applied via `apply_skill_improvement/2`.

  ## Feature gate

  The feature is guarded by a `SKILL_IMPROVEMENT` feature flag and a GrowthBook
  experiment (`tengu_copper_panda`).  In this Elixir port the feature gate
  delegates to `ClaudeCode.Services.Analytics.GrowthBook` and falls back to
  disabled when unavailable.

  ## init/0

  Registers the skill-improvement post-sampling hook when the feature is
  enabled.  Should be called once at startup.
  """

  require Logger

  alias ClaudeCode.Utils.Hooks.ApiQueryHookHelper
  alias ClaudeCode.Utils.Hooks.PostSamplingHooks

  @turn_batch_size 5

  # ── Types ─────────────────────────────────────────────────────────────────

  @type skill_update :: %{
          section: String.t(),
          change: String.t(),
          reason: String.t()
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Registers the skill-improvement post-sampling hook if the feature is enabled.
  Should be called once at startup.
  """
  @spec init() :: :ok
  def init do
    if feature_enabled?() do
      hook = create_skill_improvement_hook()
      PostSamplingHooks.register(hook)
    end

    :ok
  end

  @doc """
  Applies skill improvements to the skill file at
  `.claude/skills/<skill_name>/SKILL.md` relative to the current working
  directory.

  Uses a side-channel LLM query to rewrite the file.  Fire-and-forget — does
  not block the caller.
  """
  @spec apply_skill_improvement(String.t(), [skill_update()]) :: :ok
  def apply_skill_improvement(skill_name, updates) do
    if skill_name == "" do
      :ok
    else
      Task.start(fn ->
        do_apply_skill_improvement(skill_name, updates)
      end)

      :ok
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec create_skill_improvement_hook() :: (map() -> :ok)
  defp create_skill_improvement_hook do
    # Closure state
    state = :atomics.new(2, [])
    # index 1: last_analyzed_count, index 2: last_analyzed_index
    :atomics.put(state, 1, 0)
    :atomics.put(state, 2, 0)

    config = %{
      name: "skill_improvement",

      should_run: fn context ->
        if context[:query_source] != "repl_main_thread" do
          false
        else
          if is_nil(find_project_skill()) do
            false
          else
            user_count = Enum.count(context.messages, &(&1[:type] == "user"))
            last_analyzed_count = :atomics.get(state, 1)

            if user_count - last_analyzed_count < @turn_batch_size do
              false
            else
              :atomics.put(state, 1, user_count)
              true
            end
          end
        end
      end,

      build_messages: fn context ->
        project_skill = find_project_skill()
        last_analyzed_index = :atomics.get(state, 2)
        new_messages = Enum.drop(context.messages, last_analyzed_index)
        :atomics.put(state, 2, length(context.messages))

        skill_def = Map.get(project_skill || %{}, :content, "")

        content = """
        You are analyzing a conversation where a user is executing a skill (a repeatable process).
        Your job: identify if the user's recent messages contain preferences, requests, or corrections that should be permanently added to the skill definition for future runs.

        <skill_definition>
        #{skill_def}
        </skill_definition>

        <recent_messages>
        #{format_recent_messages(new_messages)}
        </recent_messages>

        Look for:
        - Requests to add, change, or remove steps: "can you also ask me X", "please do Y too", "don't do Z"
        - Preferences about how steps should work: "ask me about energy levels", "note the time", "use a casual tone"
        - Corrections: "no, do X instead", "always use Y", "make sure to..."

        Ignore:
        - Routine conversation that doesn't generalize (one-time answers, chitchat)
        - Things the skill already does

        Output a JSON array inside <updates> tags. Each item: {"section": "which step/section to modify or 'new step'", "change": "what to add/modify", "reason": "which user message prompted this"}.
        Output <updates>[]</updates> if no updates are needed.
        """

        [%{type: "user", content: content}]
      end,

      system_prompt:
        "You detect user preferences and process improvements during skill execution. Flag anything the user asks for that should be remembered for next time.",

      use_tools: false,

      parse_response: fn content, _context ->
        case extract_tag(content, "updates") do
          nil ->
            []

          updates_str ->
            case Jason.decode(updates_str) do
              {:ok, updates} when is_list(updates) -> updates
              _ -> []
            end
        end
      end,

      log_result: fn result, context ->
        case result do
          {:success, %{result: updates}} when updates != [] ->
            project_skill = find_project_skill()
            skill_name = Map.get(project_skill || %{}, :skill_name, "unknown")

            log_analytics_event("tengu_skill_improvement_detected", %{
              update_count: length(updates),
              uuid: elem(result, 1)[:uuid]
            })

            tool_use_context = context.tool_use_context

            if is_function(Map.get(tool_use_context, :set_app_state), 1) do
              tool_use_context.set_app_state.(fn prev ->
                Map.put(prev, :skill_improvement, %{
                  suggestion: %{skill_name: skill_name, updates: updates}
                })
              end)
            end

          _ ->
            :ok
        end
      end,

      get_model: fn _context ->
        get_small_fast_model()
      end
    }

    ApiQueryHookHelper.create_api_query_hook(config)
  end

  @spec do_apply_skill_improvement(String.t(), [skill_update()]) :: :ok
  defp do_apply_skill_improvement(skill_name, updates) do
    cwd = get_cwd()
    file_path = Path.join([cwd, ".claude", "skills", skill_name, "SKILL.md"])

    case File.read(file_path) do
      {:error, reason} ->
        Logger.error("Failed to read skill file for improvement: #{file_path} (#{reason})")

      {:ok, current_content} ->
        update_list = Enum.map_join(updates, "\n", &"- #{&1["section"] || &1[:section]}: #{&1["change"] || &1[:change]}")

        content = """
        You are editing a skill definition file. Apply the following improvements to the skill.

        <current_skill_file>
        #{current_content}
        </current_skill_file>

        <improvements>
        #{update_list}
        </improvements>

        Rules:
        - Integrate the improvements naturally into the existing structure
        - Preserve frontmatter (--- block) exactly as-is
        - Preserve the overall format and style
        - Do not remove existing content unless an improvement explicitly replaces it
        - Output the complete updated file inside <updated_file> tags
        """

        case query_model_for_skill_update(content) do
          {:ok, response_text} ->
            case extract_tag(response_text, "updated_file") do
              nil ->
                Logger.error("Skill improvement apply: no updated_file tag in response")

              updated_content ->
                case File.write(file_path, updated_content) do
                  :ok -> :ok
                  {:error, e} -> Logger.error("Failed to write skill file: #{inspect(e)}")
                end
            end

          {:error, reason} ->
            Logger.error("Skill improvement apply: API error: #{inspect(reason)}")
        end
    end
  end

  @spec format_recent_messages([map()]) :: String.t()
  defp format_recent_messages(messages) do
    messages
    |> Enum.filter(&(&1[:type] in ["user", "assistant"] or &1[:type] in [:user, :assistant]))
    |> Enum.map(fn m ->
      role = if m[:type] in ["user", :user], do: "User", else: "Assistant"
      content = get_message_text(m)
      "#{role}: #{String.slice(content, 0, 500)}"
    end)
    |> Enum.join("\n\n")
  end

  @spec get_message_text(map()) :: String.t()
  defp get_message_text(%{message: %{content: content}}) when is_binary(content) do
    content
  end

  defp get_message_text(%{message: %{content: content}}) when is_list(content) do
    content
    |> Enum.filter(&(&1[:type] == "text"))
    |> Enum.map_join("", & &1[:text])
  end

  defp get_message_text(_), do: ""

  @spec extract_tag(String.t(), String.t()) :: String.t() | nil
  defp extract_tag(content, tag) do
    case Regex.run(~r/<#{tag}>(.*?)<\/#{tag}>/s, content, capture: :all_but_first) do
      [match] -> match
      _ -> nil
    end
  end

  @spec find_project_skill() :: map() | nil
  defp find_project_skill do
    skills = get_invoked_skills()

    Enum.find_value(skills, fn {_key, info} ->
      if String.starts_with?(Map.get(info, :skill_path, ""), "projectSettings:") do
        info
      end
    end)
  rescue
    _ -> nil
  end

  @spec get_invoked_skills() :: [{term(), map()}]
  defp get_invoked_skills do
    ClaudeCode.Bootstrap.State.get_invoked_skills_for_agent(nil)
  rescue
    _ -> []
  end

  @spec feature_enabled?() :: boolean()
  defp feature_enabled? do
    ClaudeCode.Services.Analytics.GrowthBook.feature_enabled?("SKILL_IMPROVEMENT") and
      ClaudeCode.Services.Analytics.GrowthBook.get_feature_value("tengu_copper_panda", false)
  rescue
    _ -> false
  end

  @spec get_small_fast_model() :: String.t()
  defp get_small_fast_model do
    ClaudeCode.Utils.Model.get_small_fast_model()
  rescue
    _ -> "claude-haiku-4-5"
  end

  @spec get_cwd() :: String.t()
  defp get_cwd do
    ClaudeCode.Utils.Cwd.get_cwd()
  rescue
    _ -> File.cwd!()
  end

  @spec query_model_for_skill_update(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp query_model_for_skill_update(content) do
    model = get_small_fast_model()

    case ClaudeCode.Services.API.query_without_streaming(%{
           messages: [%{type: "user", content: content}],
           system_prompt: "You edit skill definition files to incorporate user preferences. Output only the updated file content.",
           model: model
         }) do
      {:ok, response} ->
        text =
          case get_in(response, [:message, :content]) do
            content_list when is_list(content_list) ->
              content_list
              |> Enum.filter(&(&1[:type] == "text"))
              |> Enum.map_join("", & &1[:text])

            content when is_binary(content) ->
              content

            _ ->
              ""
          end

        {:ok, String.trim(text)}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  @spec log_analytics_event(String.t(), map()) :: :ok
  defp log_analytics_event(event_name, metadata) do
    ClaudeCode.Services.Analytics.log_event(event_name, metadata)
  rescue
    _ -> :ok
  end
end
