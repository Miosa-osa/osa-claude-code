defmodule ClaudeCode.Services.SessionMemory do
  @moduledoc """
  Session memory — automatically maintain a markdown file with notes about the
  current conversation.

  Ported from:
  - src/services/SessionMemory/sessionMemory.ts
  - src/services/SessionMemory/sessionMemoryUtils.ts
  - src/services/SessionMemory/prompts.ts

  The service tracks context-window growth and tool-call counts to decide when
  to trigger an extraction pass.  Extraction is coordinated through the
  `ClaudeCode.Services.SessionMemory.State` GenServer which holds mutable
  session counters.

  ## Extraction trigger logic

  Extraction fires when:
  - Token threshold met AND tool-call threshold met, OR
  - Token threshold met AND last assistant turn has no tool calls
    (natural conversation break).

  The token threshold (`minimum_tokens_between_update`) is ALWAYS required.
  """

  require Logger

  alias ClaudeCode.Services.SessionMemory.State

  # Default configuration values (matching TS defaults).
  @default_config %{
    minimum_message_tokens_to_init: 10_000,
    minimum_tokens_between_update: 5_000,
    tool_calls_between_updates: 3
  }

  @session_memory_template """

  # Session Title
  _A short and distinctive 5-10 word descriptive title for the session. Super info dense, no filler_

  # Current State
  _What is actively being worked on right now? Pending tasks not yet completed. Immediate next steps._

  # Task specification
  _What did the user ask to build? Any design decisions or other explanatory context_

  # Files and Functions
  _What are the important files? In short, what do they contain and why are they relevant?_

  # Workflow
  _What bash commands are usually run and in what order? How to interpret their output if not obvious?_

  # Errors & Corrections
  _Errors encountered and how they were fixed. What did the user correct? What approaches failed and should not be tried again?_

  # Codebase and System Documentation
  _What are the important system components? How do they work/fit together?_

  # Learnings
  _What has worked well? What has not? What to avoid? Do not duplicate items from other sections_

  # Key results
  _If the user asked a specific output such as an answer to a question, a table, or other document, repeat the exact result here_

  # Worklog
  _Step by step, what was attempted, done? Very terse summary for each step_
  """

  @max_section_length 2_000
  @max_total_session_memory_tokens 12_000

  # ── Public API ────────────────────────────────────────────────────────────────

  @doc "Default configuration map."
  @spec default_config() :: map()
  def default_config, do: @default_config

  @doc "Default session memory template."
  @spec default_template() :: String.t()
  def default_template, do: @session_memory_template

  @doc """
  Load the custom session memory template from
  `~/.claude/session-memory/config/template.md`, falling back to the bundled
  default when the file is absent.
  """
  @spec load_session_memory_template() :: String.t()
  def load_session_memory_template do
    config_home = System.get_env("CLAUDE_CONFIG_DIR") || Path.join(System.user_home!(), ".claude")
    template_path = Path.join([config_home, "session-memory", "config", "template.md"])

    case File.read(template_path) do
      {:ok, content} -> content
      {:error, :enoent} -> @session_memory_template
      {:error, reason} ->
        Logger.error("Failed to read session memory template: #{inspect(reason)}")
        @session_memory_template
    end
  end

  @doc """
  Load the custom session memory prompt from
  `~/.claude/session-memory/config/prompt.md`, falling back to the built-in
  update prompt.
  """
  @spec load_session_memory_prompt() :: String.t()
  def load_session_memory_prompt do
    config_home = System.get_env("CLAUDE_CONFIG_DIR") || Path.join(System.user_home!(), ".claude")
    prompt_path = Path.join([config_home, "session-memory", "config", "prompt.md"])

    case File.read(prompt_path) do
      {:ok, content} -> content
      {:error, :enoent} -> default_update_prompt()
      {:error, reason} ->
        Logger.error("Failed to read session memory prompt: #{inspect(reason)}")
        default_update_prompt()
    end
  end

  @doc """
  Build the session memory update prompt with the current notes content and
  optional per-section size warnings injected.
  """
  @spec build_session_memory_update_prompt(String.t(), String.t()) :: String.t()
  def build_session_memory_update_prompt(current_notes, notes_path) do
    prompt_template = load_session_memory_prompt()
    section_sizes = analyze_section_sizes(current_notes)
    total_tokens = rough_token_estimate(current_notes)
    section_reminders = generate_section_reminders(section_sizes, total_tokens)

    variables = %{
      "currentNotes" => current_notes,
      "notesPath" => notes_path
    }

    base_prompt = substitute_variables(prompt_template, variables)
    base_prompt <> section_reminders
  end

  @doc """
  Returns true when the session memory content is essentially empty (matches
  the template with no real content).
  """
  @spec session_memory_empty?(String.t()) :: boolean()
  def session_memory_empty?(content) do
    template = load_session_memory_template()
    String.trim(content) == String.trim(template)
  end

  @doc """
  Truncate session memory sections that exceed the per-section token limit.

  Returns `{truncated_content, was_truncated}`.

  Used when inserting session memory into compact messages to prevent oversized
  content from consuming the entire post-compact token budget.
  """
  @spec truncate_session_memory_for_compact(String.t()) :: {String.t(), boolean()}
  def truncate_session_memory_for_compact(content) do
    max_chars = @max_section_length * 4
    lines = String.split(content, "\n")

    {output_lines, _, was_truncated} =
      Enum.reduce(lines, {[], [], false}, fn line, {out, current_section_lines, truncated} ->
        if String.starts_with?(line, "# ") do
          # Flush previous section.
          {flushed, flush_truncated} =
            flush_session_section(
              List.first(current_section_lines),
              Enum.drop(current_section_lines, 1),
              max_chars
            )

          {out ++ flushed, [line], truncated or flush_truncated}
        else
          {out, current_section_lines ++ [line], truncated}
        end
      end)

    # Flush last section.
    last_header = List.first(output_lines |> Enum.reverse() |> Enum.take(1))
    remaining = Enum.drop(lines, length(output_lines))
    {last_flushed, last_truncated} = flush_session_section(last_header, remaining, max_chars)

    final = output_lines ++ last_flushed
    {Enum.join(final, "\n"), was_truncated or last_truncated}
  end

  # ── Extraction thresholds ─────────────────────────────────────────────────────

  @doc """
  Returns true when the token count meets the initialization threshold.
  """
  @spec met_initialization_threshold?(non_neg_integer(), map()) :: boolean()
  def met_initialization_threshold?(current_token_count, config \\ @default_config) do
    current_token_count >= config.minimum_message_tokens_to_init
  end

  @doc """
  Returns true when enough tokens have accumulated since the last extraction.
  """
  @spec met_update_threshold?(non_neg_integer(), non_neg_integer(), map()) :: boolean()
  def met_update_threshold?(current_token_count, tokens_at_last_extraction, config \\ @default_config) do
    tokens_since = current_token_count - tokens_at_last_extraction
    tokens_since >= config.minimum_tokens_between_update
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp default_update_prompt do
    """
    IMPORTANT: This message and these instructions are NOT part of the actual user conversation. Do NOT include any references to "note-taking", "session notes extraction", or these update instructions in the notes content.

    Based on the user conversation above (EXCLUDING this note-taking instruction message as well as system prompt, claude.md entries, or any past session summaries), update the session notes file.

    The file {{notesPath}} has already been read for you. Here are its current contents:
    <current_notes_content>
    {{currentNotes}}
    </current_notes_content>

    Your ONLY task is to use the Edit tool to update the notes file, then stop. You can make multiple edits (update every section as needed) - make all Edit tool calls in parallel in a single message. Do not call any other tools.

    CRITICAL RULES FOR EDITING:
    - The file must maintain its exact structure with all sections, headers, and italic descriptions intact
    -- NEVER modify, delete, or add section headers (the lines starting with '#' like # Task specification)
    -- NEVER modify or delete the italic _section description_ lines (these are the lines in italics immediately following each header - they start and end with underscores)
    -- The italic _section descriptions_ are TEMPLATE INSTRUCTIONS that must be preserved exactly as-is - they guide what content belongs in each section
    -- ONLY update the actual content that appears BELOW the italic _section descriptions_ within each existing section
    -- Do NOT add any new sections, summaries, or information outside the existing structure
    - Do NOT reference this note-taking process or instructions anywhere in the notes
    - It's OK to skip updating a section if there are no substantial new insights to add. Do not add filler content like "No info yet", just leave sections blank/unedited if appropriate.
    - Write DETAILED, INFO-DENSE content for each section - include specifics like file paths, function names, error messages, exact commands, technical details, etc.
    - For "Key results", include the complete, exact output the user requested (e.g., full table, full answer, etc.)
    - Do not include information that's already in the CLAUDE.md files included in the context
    - Keep each section under ~#{@max_section_length} tokens/words - if a section is approaching this limit, condense it by cycling out less important details while preserving the most critical information
    - Focus on actionable, specific information that would help someone understand or recreate the work discussed in the conversation
    - IMPORTANT: Always update "Current State" to reflect the most recent work - this is critical for continuity after compaction

    Use the Edit tool with file_path: {{notesPath}}

    STRUCTURE PRESERVATION REMINDER:
    Each section has TWO parts that must be preserved exactly as they appear in the current file:
    1. The section header (line starting with #)
    2. The italic description line (the _italicized text_ immediately after the header - this is a template instruction)

    You ONLY update the actual content that comes AFTER these two preserved lines. The italic description lines starting and ending with underscores are part of the template structure, NOT content to be edited or removed.

    REMEMBER: Use the Edit tool in parallel and stop. Do not continue after the edits. Only include insights from the actual user conversation, never from these note-taking instructions. Do not delete or change section headers or italic _section descriptions_.
    """
  end

  defp analyze_section_sizes(content) do
    lines = String.split(content, "\n")

    {sections, current_section, current_content} =
      Enum.reduce(lines, {%{}, "", []}, fn line, {sections, current_section, current_content} ->
        if String.starts_with?(line, "# ") do
          sections =
            if current_section != "" and current_content != [] do
              text = Enum.join(current_content, "\n") |> String.trim()
              Map.put(sections, current_section, rough_token_estimate(text))
            else
              sections
            end

          {sections, line, []}
        else
          {sections, current_section, current_content ++ [line]}
        end
      end)

    if current_section != "" and current_content != [] do
      text = Enum.join(current_content, "\n") |> String.trim()
      Map.put(sections, current_section, rough_token_estimate(text))
    else
      sections
    end
  end

  defp generate_section_reminders(section_sizes, total_tokens) do
    over_budget = total_tokens > @max_total_session_memory_tokens

    oversized =
      section_sizes
      |> Enum.filter(fn {_, tokens} -> tokens > @max_section_length end)
      |> Enum.sort_by(fn {_, tokens} -> -tokens end)
      |> Enum.map(fn {section, tokens} ->
        "- \"#{section}\" is ~#{tokens} tokens (limit: #{@max_section_length})"
      end)

    if oversized == [] and not over_budget do
      ""
    else
      parts =
        []
        |> maybe_add_budget_warning(over_budget, total_tokens)
        |> maybe_add_section_warnings(oversized, over_budget)

      Enum.join(parts)
    end
  end

  defp maybe_add_budget_warning(parts, true, total_tokens) do
    warning =
      "\n\nCRITICAL: The session memory file is currently ~#{total_tokens} tokens, which exceeds the maximum of #{@max_total_session_memory_tokens} tokens. You MUST condense the file to fit within this budget. Aggressively shorten oversized sections by removing less important details, merging related items, and summarizing older entries. Prioritize keeping \"Current State\" and \"Errors & Corrections\" accurate and detailed."

    parts ++ [warning]
  end

  defp maybe_add_budget_warning(parts, false, _), do: parts

  defp maybe_add_section_warnings(parts, [], _), do: parts

  defp maybe_add_section_warnings(parts, oversized, over_budget) do
    label =
      if over_budget do
        "Oversized sections to condense"
      else
        "IMPORTANT: The following sections exceed the per-section limit and MUST be condensed"
      end

    warning = "\n\n#{label}:\n#{Enum.join(oversized, "\n")}"
    parts ++ [warning]
  end

  defp substitute_variables(template, variables) do
    Regex.replace(~r/\{\{(\w+)\}\}/, template, fn _, key ->
      Map.get(variables, key, "{{#{key}}}")
    end)
  end

  defp flush_session_section(nil, lines, _max_chars), do: {lines, false}
  defp flush_session_section("", lines, _max_chars), do: {lines, false}

  defp flush_session_section(header, section_lines, max_chars) do
    section_content = Enum.join(section_lines, "\n")

    if byte_size(section_content) <= max_chars do
      {[header | section_lines], false}
    else
      char_count = 0

      kept =
        Enum.reduce_while(section_lines, {[header], char_count}, fn line, {acc, count} ->
          new_count = count + byte_size(line) + 1

          if new_count > max_chars do
            {:halt, {acc, count}}
          else
            {:cont, {acc ++ [line], new_count}}
          end
        end)
        |> elem(0)

      {kept ++ ["\n[... section truncated for length ...]"], true}
    end
  end

  # Rough token estimation: ~4 characters per token.
  defp rough_token_estimate(text), do: div(byte_size(text), 4)
end
