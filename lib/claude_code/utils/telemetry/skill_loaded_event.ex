defmodule ClaudeCode.Utils.Telemetry.SkillLoadedEvent do
  @moduledoc """
  Emit `tengu_skill_loaded` once per skill available at session startup.

  Ported from: src/utils/telemetry/skillLoadedEvent.ts

  Enables analytics on which skills are available across sessions without
  requiring per-invocation tracking overhead.
  """

  alias ClaudeCode.Utils.Telemetry.Events

  @doc """
  Emit a `tengu_skill_loaded` event for each prompt-type skill in `skills`.

  `skills` is a list of maps matching:
      %{
        type: "prompt",
        name: String.t(),
        source: String.t(),
        loaded_from: String.t(),
        kind: String.t() | nil
      }

  `context_window_tokens` is used to compute the skill char budget.
  """
  @spec log_skills_loaded([map()], non_neg_integer()) :: :ok
  def log_skills_loaded(skills, context_window_tokens) do
    skill_budget = get_char_budget(context_window_tokens)

    skills
    |> Enum.filter(&(&1[:type] == "prompt"))
    |> Enum.each(fn skill ->
      meta =
        %{
          "_PROTO_skill_name" => skill[:name],
          "skill_source" => skill[:source],
          "skill_loaded_from" => skill[:loaded_from],
          "skill_budget" => "#{skill_budget}"
        }

      meta =
        case skill[:kind] do
          nil -> meta
          kind -> Map.put(meta, "skill_kind", kind)
        end

      Events.log_otel_event("tengu_skill_loaded", meta)
    end)

    :ok
  end

  # ── Char budget helper ─────────────────────────────────────────────────

  @doc """
  Compute the character budget available for skill prompts given the context
  window size in tokens.

  Mirrors `getCharBudget` from `src/tools/SkillTool/prompt.ts`.

  A rough approximation: 1 token ≈ 4 characters (standard GPT heuristic).
  We reserve 20 % of the window for system prompt overhead and conversation
  history, then allocate the rest to skill content.
  """
  @spec get_char_budget(non_neg_integer()) :: non_neg_integer()
  def get_char_budget(context_window_tokens) do
    chars_per_token = 4
    overhead_fraction = 0.20

    available_tokens = trunc(context_window_tokens * (1.0 - overhead_fraction))
    available_tokens * chars_per_token
  end
end
