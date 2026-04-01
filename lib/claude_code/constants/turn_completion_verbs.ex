defmodule ClaudeCode.Constants.TurnCompletionVerbs do
  @moduledoc """
  Past-tense verbs used in turn completion messages.

  These verbs work naturally with "for [duration]"
  (e.g. "Worked for 5s").

  Ported from: src/constants/turnCompletionVerbs.ts
  """

  @doc "Returns the list of turn completion verbs."
  @spec turn_completion_verbs() :: [String.t()]
  def turn_completion_verbs do
    [
      "Baked",
      "Brewed",
      "Churned",
      "Cogitated",
      "Cooked",
      "Crunched",
      "Sautéed",
      "Worked"
    ]
  end
end
