defmodule ClaudeCode.Tools.AskUserQuestion do
  @moduledoc """
  Pause execution to ask the user one or more multiple-choice questions.

  Ported from: src/tools/AskUserQuestionTool/AskUserQuestionTool.tsx

  The model assembles a list of 1–4 questions, each with 2–4 option choices.
  The tool pauses execution, delivers the questions to the UI callback registered
  in the context, and waits for the user's answers before returning.

  ## Delivery mechanism

  If `context.on_ask_user` is a function, it is called with the questions payload
  and expected to return `{:ok, answers_map}` where the keys are question strings
  and the values are the selected option labels (comma-separated for multi-select).

  In non-interactive (headless) sessions the tool falls back to auto-selecting
  the first option of each question and logging a warning.

  ## Input shape

  ```
  %{
    "questions" => [
      %{
        "question"    => "Which approach?",
        "header"      => "Approach",
        "options"     => [
          %{"label" => "Option A", "description" => "Explanation"},
          %{"label" => "Option B", "description" => "Explanation"}
        ],
        "multiSelect" => false
      }
    ]
  }
  ```

  ## Output

  Returns the questions list and an `answers` map keyed by question text.
  """

  use ClaudeCode.Tool

  require Logger

  @max_questions 4
  @min_options 2
  @max_options 4

  @impl ClaudeCode.Tool
  def name, do: "AskUserQuestion"

  @impl ClaudeCode.Tool
  def description do
    """
    Ask the user one or more multiple-choice questions and wait for their answers.

    Use this tool when you need clarification to proceed — for example when choosing
    between implementation approaches, confirming destructive operations, or gathering
    requirements.

    Each question must have 2–4 options.  You may ask 1–4 questions per call.
    All question texts and all option labels within a question must be unique.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "questions" => %{
          "type" => "array",
          "description" => "Questions to ask the user (1–4 questions).",
          "minItems" => 1,
          "maxItems" => @max_questions,
          "items" => %{
            "type" => "object",
            "properties" => %{
              "question" => %{
                "type" => "string",
                "description" =>
                  "The complete question text. Should be clear and end with a question mark."
              },
              "header" => %{
                "type" => "string",
                "description" => "Very short label for display (e.g. \"Auth method\", \"Approach\")"
              },
              "options" => %{
                "type" => "array",
                "minItems" => @min_options,
                "maxItems" => @max_options,
                "items" => %{
                  "type" => "object",
                  "properties" => %{
                    "label" => %{
                      "type" => "string",
                      "description" => "Concise display text (1–5 words)"
                    },
                    "description" => %{
                      "type" => "string",
                      "description" => "Explanation shown alongside the option"
                    }
                  },
                  "required" => ["label", "description"]
                }
              },
              "multiSelect" => %{
                "type" => "boolean",
                "description" => "Allow multiple selections. Defaults to false.",
                "default" => false
              }
            },
            "required" => ["question", "header", "options"]
          }
        }
      },
      "required" => ["questions"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"questions" => questions}, _ctx) when is_list(questions) do
    if length(questions) < 1 or length(questions) > @max_questions do
      {:error, "questions must have 1–#{@max_questions} items", 1}
    else
      case validate_questions_unique(questions) do
        :ok -> validate_each_question(questions)
        err -> err
      end
    end
  end

  def validate_input(_, _), do: {:error, "questions is required", 1}

  @impl ClaudeCode.Tool
  def check_permissions(_params, context) do
    # Non-interactive sessions should not block waiting for user input.
    if get_in(context, [:options, :is_non_interactive_session]) do
      :allow
    else
      :allow
    end
  end

  @impl ClaudeCode.Tool
  def execute(%{"questions" => questions}, context) do
    is_non_interactive = get_in(context, [:options, :is_non_interactive_session]) || false
    ask_callback = Map.get(context, :on_ask_user)

    answers =
      cond do
        is_non_interactive or is_nil(ask_callback) ->
          # Headless fallback: auto-select first option for each question.
          Logger.warning(
            "[AskUserQuestion] Non-interactive session — auto-selecting first option for each question"
          )

          Enum.into(questions, %{}, fn q ->
            first_label = get_in(q, ["options", Access.at(0), "label"]) || "Option 1"
            {Map.get(q, "question", ""), first_label}
          end)

        is_function(ask_callback, 1) ->
          case ask_callback.(questions) do
            {:ok, ans} when is_map(ans) -> ans
            _ -> auto_answers(questions)
          end

        true ->
          auto_answers(questions)
      end

    result = format_result(questions, answers)
    {:ok, ClaudeCode.Tool.ok_result(result)}
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: false

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def interrupt_behavior, do: :block

  @impl ClaudeCode.Tool
  def search_hint, do: "prompt the user with a multiple-choice question"

  # ── Private ───────────────────────────────────────────────────────────────────

  defp validate_questions_unique(questions) do
    texts = Enum.map(questions, &Map.get(&1, "question", ""))

    if length(texts) != length(Enum.uniq(texts)) do
      {:error, "All question texts must be unique", 1}
    else
      :ok
    end
  end

  defp validate_each_question([]), do: :ok

  defp validate_each_question([q | rest]) do
    options = Map.get(q, "options", [])
    labels = Enum.map(options, &Map.get(&1, "label", ""))

    cond do
      length(options) < @min_options or length(options) > @max_options ->
        {:error,
         "Each question must have #{@min_options}–#{@max_options} options", 1}

      length(labels) != length(Enum.uniq(labels)) ->
        {:error, "Option labels must be unique within each question", 1}

      true ->
        validate_each_question(rest)
    end
  end

  defp auto_answers(questions) do
    Enum.into(questions, %{}, fn q ->
      first_label = get_in(q, ["options", Access.at(0), "label"]) || ""
      {Map.get(q, "question", ""), first_label}
    end)
  end

  defp format_result(questions, answers) do
    lines =
      Enum.map(questions, fn q ->
        question_text = Map.get(q, "question", "")
        answer = Map.get(answers, question_text, "(no answer)")
        "Q: #{question_text}\nA: #{answer}"
      end)

    Enum.join(lines, "\n\n")
  end
end
