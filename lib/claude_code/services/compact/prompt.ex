defmodule ClaudeCode.Services.Compact.Prompt do
  @moduledoc """
  Compact prompt templates and summary formatting.

  Ported from: src/services/compact/prompt.ts

  The compaction flow sends a "summarise this conversation" request to Claude.
  This module owns every string that is part of that request:

  - `get_compact_prompt/1`         — full compaction prompt
  - `get_partial_compact_prompt/2` — partial compaction prompt (directional)
  - `get_compact_user_summary_message/3` — formats the resulting summary for
    injection back into the conversation as a :user message

  The `<analysis>` block in the model response is a drafting scratchpad that
  improves summary quality; `format_compact_summary/1` strips it so only the
  `<summary>` block reaches the conversation history.
  """

  # ── Preamble ─────────────────────────────────────────────────────────────────

  # Aggressive no-tools preamble. On Sonnet 4.6+ adaptive-thinking models the
  # model sometimes attempts a tool call despite the weaker trailer instruction.
  @no_tools_preamble """
  CRITICAL: Respond with TEXT ONLY. Do NOT call any tools.

  - Do NOT use Read, Bash, Grep, Glob, Edit, Write, or ANY other tool.
  - You already have all the context you need in the conversation above.
  - Tool calls will be REJECTED and will waste your only turn — you will fail the task.
  - Your entire response must be plain text: an <analysis> block followed by a <summary> block.

  """

  @no_tools_trailer "\n\nREMINDER: Do NOT call any tools. Respond with plain text only — " <>
                      "an <analysis> block followed by a <summary> block. " <>
                      "Tool calls will be rejected and you will fail the task."

  # ── Analysis instructions ─────────────────────────────────────────────────────

  @detailed_analysis_instruction_base """
  Before providing your final summary, wrap your analysis in <analysis> tags to organize your thoughts and ensure you've covered all necessary points. In your analysis process:

  1. Chronologically analyze each message and section of the conversation. For each section thoroughly identify:
     - The user's explicit requests and intents
     - Your approach to addressing the user's requests
     - Key decisions, technical concepts and code patterns
     - Specific details like:
       - file names
       - full code snippets
       - function signatures
       - file edits
     - Errors that you ran into and how you fixed them
     - Pay special attention to specific user feedback that you received, especially if the user told you to do something differently.
  2. Double-check for technical accuracy and completeness, addressing each required element thoroughly.\
  """

  @detailed_analysis_instruction_partial """
  Before providing your final summary, wrap your analysis in <analysis> tags to organize your thoughts and ensure you've covered all necessary points. In your analysis process:

  1. Analyze the recent messages chronologically. For each section thoroughly identify:
     - The user's explicit requests and intents
     - Your approach to addressing the user's requests
     - Key decisions, technical concepts and code patterns
     - Specific details like:
       - file names
       - full code snippets
       - function signatures
       - file edits
     - Errors that you ran into and how you fixed them
     - Pay special attention to specific user feedback that you received, especially if the user told you to do something differently.
  2. Double-check for technical accuracy and completeness, addressing each required element thoroughly.\
  """

  # ── Base compact prompt ───────────────────────────────────────────────────────

  @base_compact_prompt """
  Your task is to create a detailed summary of the conversation so far, paying close attention to the user's explicit requests and your previous actions.
  This summary should be thorough in capturing technical details, code patterns, and architectural decisions that would be essential for continuing development work without losing context.

  #{@detailed_analysis_instruction_base}

  Your summary should include the following sections:

  1. Primary Request and Intent: Capture all of the user's explicit requests and intents in detail
  2. Key Technical Concepts: List all important technical concepts, technologies, and frameworks discussed.
  3. Files and Code Sections: Enumerate specific files and code sections examined, modified, or created. Pay special attention to the most recent messages and include full code snippets where applicable and include a summary of why this file read or edit is important.
  4. Errors and fixes: List all errors that you ran into, and how you fixed them. Pay special attention to specific user feedback that you received, especially if the user told you to do something differently.
  5. Problem Solving: Document problems solved and any ongoing troubleshooting efforts.
  6. All user messages: List ALL user messages that are not tool results. These are critical for understanding the users' feedback and changing intent.
  7. Pending Tasks: Outline any pending tasks that you have explicitly been asked to work on.
  8. Current Work: Describe in detail precisely what was being worked on immediately before this summary request, paying special attention to the most recent messages from both user and assistant. Include file names and code snippets where applicable.
  9. Optional Next Step: List the next step that you will take that is related to the most recent work you were doing. IMPORTANT: ensure that this step is DIRECTLY in line with the user's most recent explicit requests, and the task you were working on immediately before this summary request. If your last task was concluded, then only list next steps if they are explicitly in line with the users request. Do not start on tangential requests or really old requests that were already completed without confirming with the user first.
                         If there is a next step, include direct quotes from the most recent conversation showing exactly what task you were working on and where you left off. This should be verbatim to ensure there's no drift in task interpretation.

  Here's an example of how your output should be structured:

  <example>
  <analysis>
  [Your thought process, ensuring all points are covered thoroughly and accurately]
  </analysis>

  <summary>
  1. Primary Request and Intent:
     [Detailed description]

  2. Key Technical Concepts:
     - [Concept 1]
     - [Concept 2]
     - [...]

  3. Files and Code Sections:
     - [File Name 1]
        - [Summary of why this file is important]
        - [Summary of the changes made to this file, if any]
        - [Important Code Snippet]
     - [File Name 2]
        - [Important Code Snippet]
     - [...]

  4. Errors and fixes:
      - [Detailed description of error 1]:
        - [How you fixed the error]
        - [User feedback on the error if any]
      - [...]

  5. Problem Solving:
     [Description of solved problems and ongoing troubleshooting]

  6. All user messages:
      - [Detailed non tool use user message]
      - [...]

  7. Pending Tasks:
     - [Task 1]
     - [Task 2]
     - [...]

  8. Current Work:
     [Precise description of current work]

  9. Optional Next Step:
     [Optional Next step to take]

  </summary>
  </example>

  Please provide your summary based on the conversation so far, following this structure and ensuring precision and thoroughness in your response.

  There may be additional summarization instructions provided in the included context. If so, remember to follow these instructions when creating the above summary. Examples of instructions include:
  <example>
  ## Compact Instructions
  When summarizing the conversation focus on typescript code changes and also remember the mistakes you made and how you fixed them.
  </example>

  <example>
  # Summary instructions
  When you are using compact - please focus on test output and code changes. Include file reads verbatim.
  </example>
  """

  # ── Partial compact prompts ───────────────────────────────────────────────────

  @partial_compact_prompt_from """
  Your task is to create a detailed summary of the RECENT portion of the conversation — the messages that follow earlier retained context. The earlier messages are being kept intact and do NOT need to be summarized. Focus your summary on what was discussed, learned, and accomplished in the recent messages only.

  #{@detailed_analysis_instruction_partial}

  Your summary should include the following sections:

  1. Primary Request and Intent: Capture the user's explicit requests and intents from the recent messages
  2. Key Technical Concepts: List important technical concepts, technologies, and frameworks discussed recently.
  3. Files and Code Sections: Enumerate specific files and code sections examined, modified, or created. Include full code snippets where applicable and include a summary of why this file read or edit is important.
  4. Errors and fixes: List errors encountered and how they were fixed.
  5. Problem Solving: Document problems solved and any ongoing troubleshooting efforts.
  6. All user messages: List ALL user messages from the recent portion that are not tool results.
  7. Pending Tasks: Outline any pending tasks from the recent messages.
  8. Current Work: Describe precisely what was being worked on immediately before this summary request.
  9. Optional Next Step: List the next step related to the most recent work. Include direct quotes from the most recent conversation.

  Here's an example of how your output should be structured:

  <example>
  <analysis>
  [Your thought process, ensuring all points are covered thoroughly and accurately]
  </analysis>

  <summary>
  1. Primary Request and Intent:
     [Detailed description]

  2. Key Technical Concepts:
     - [Concept 1]
     - [Concept 2]

  3. Files and Code Sections:
     - [File Name 1]
        - [Summary of why this file is important]
        - [Important Code Snippet]

  4. Errors and fixes:
      - [Error description]:
        - [How you fixed it]

  5. Problem Solving:
     [Description]

  6. All user messages:
      - [Detailed non tool use user message]

  7. Pending Tasks:
     - [Task 1]

  8. Current Work:
     [Precise description of current work]

  9. Optional Next Step:
     [Optional Next step to take]

  </summary>
  </example>

  Please provide your summary based on the RECENT messages only (after the retained earlier context), following this structure and ensuring precision and thoroughness in your response.
  """

  @partial_compact_prompt_up_to """
  Your task is to create a detailed summary of this conversation. This summary will be placed at the start of a continuing session; newer messages that build on this context will follow after your summary (you do not see them here). Summarize thoroughly so that someone reading only your summary and then the newer messages can fully understand what happened and continue the work.

  #{@detailed_analysis_instruction_base}

  Your summary should include the following sections:

  1. Primary Request and Intent: Capture the user's explicit requests and intents in detail
  2. Key Technical Concepts: List important technical concepts, technologies, and frameworks discussed.
  3. Files and Code Sections: Enumerate specific files and code sections examined, modified, or created. Include full code snippets where applicable and include a summary of why this file read or edit is important.
  4. Errors and fixes: List errors encountered and how they were fixed.
  5. Problem Solving: Document problems solved and any ongoing troubleshooting efforts.
  6. All user messages: List ALL user messages that are not tool results.
  7. Pending Tasks: Outline any pending tasks.
  8. Work Completed: Describe what was accomplished by the end of this portion.
  9. Context for Continuing Work: Summarize any context, decisions, or state that would be needed to understand and continue the work in subsequent messages.

  Here's an example of how your output should be structured:

  <example>
  <analysis>
  [Your thought process, ensuring all points are covered thoroughly and accurately]
  </analysis>

  <summary>
  1. Primary Request and Intent:
     [Detailed description]

  2. Key Technical Concepts:
     - [Concept 1]
     - [Concept 2]

  3. Files and Code Sections:
     - [File Name 1]
        - [Summary of why this file is important]
        - [Important Code Snippet]

  4. Errors and fixes:
      - [Error description]:
        - [How you fixed it]

  5. Problem Solving:
     [Description]

  6. All user messages:
      - [Detailed non tool use user message]

  7. Pending Tasks:
     - [Task 1]

  8. Work Completed:
     [Description of what was accomplished]

  9. Context for Continuing Work:
     [Key context, decisions, or state needed to continue the work]

  </summary>
  </example>

  Please provide your summary following this structure, ensuring precision and thoroughness in your response.
  """

  # ── Public API ───────────────────────────────────────────────────────────────

  @doc """
  Build the compact prompt for a full-conversation compaction.

  Appends `custom_instructions` (if any) between the template and the
  no-tools trailer.
  """
  @spec get_compact_prompt(String.t() | nil) :: String.t()
  def get_compact_prompt(custom_instructions \\ nil) do
    assemble(@no_tools_preamble <> @base_compact_prompt, custom_instructions)
  end

  @doc """
  Build the partial compact prompt.

  `direction` is `:from` (summarise recent tail) or `:up_to` (summarise prefix).
  """
  @spec get_partial_compact_prompt(String.t() | nil, :from | :up_to) :: String.t()
  def get_partial_compact_prompt(custom_instructions \\ nil, direction \\ :from) do
    template =
      if direction == :up_to,
        do: @partial_compact_prompt_up_to,
        else: @partial_compact_prompt_from

    assemble(@no_tools_preamble <> template, custom_instructions)
  end

  @doc """
  Format a raw summary string for injection into the conversation.

  Strips the `<analysis>` scratchpad block, replaces `<summary>` XML tags with
  a plain-text "Summary:" header, and collapses excessive blank lines.

  When `suppress_follow_up_questions` is true (used for auto-compact), instructs
  the model to resume without asking the user any questions.
  """
  @spec get_compact_user_summary_message(
          String.t(),
          boolean(),
          String.t() | nil
        ) :: String.t()
  def get_compact_user_summary_message(summary, suppress_follow_up \\ false, transcript_path \\ nil) do
    formatted = format_compact_summary(summary)

    base =
      "This session is being continued from a previous conversation that ran out of context. " <>
        "The summary below covers the earlier portion of the conversation.\n\n#{formatted}"

    base =
      if transcript_path do
        base <>
          "\n\nIf you need specific details from before compaction (like exact code snippets, " <>
          "error messages, or content you generated), read the full transcript at: #{transcript_path}"
      else
        base
      end

    if suppress_follow_up do
      base <>
        "\nContinue the conversation from where it left off without asking the user any " <>
        "further questions. Resume directly — do not acknowledge the summary, do not recap " <>
        "what was happening, do not preface with \"I'll continue\" or similar. Pick up the " <>
        "last task as if the break never happened."
    else
      base
    end
  end

  @doc """
  Strip the `<analysis>` block from a raw summary and format `<summary>` tags.

  The analysis block is a model drafting scratchpad that improves summary
  quality; it has no informational value once the summary is written.
  """
  @spec format_compact_summary(String.t()) :: String.t()
  def format_compact_summary(summary) do
    # Strip analysis section
    formatted = Regex.replace(~r/<analysis>[\s\S]*?<\/analysis>/, summary, "")

    # Replace <summary>...</summary> with "Summary:\n..."
    formatted =
      case Regex.run(~r/<summary>([\s\S]*?)<\/summary>/, formatted) do
        [full_match, content] ->
          trimmed = String.trim(content)
          String.replace(formatted, full_match, "Summary:\n#{trimmed}")

        _ ->
          formatted
      end

    # Collapse excess blank lines
    formatted = Regex.replace(~r/\n\n+/, formatted, "\n\n")

    String.trim(formatted)
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  defp assemble(template, nil), do: template <> @no_tools_trailer
  defp assemble(template, ""), do: template <> @no_tools_trailer

  defp assemble(template, custom_instructions) do
    template <>
      "\n\nAdditional Instructions:\n#{custom_instructions}" <>
      @no_tools_trailer
  end
end
