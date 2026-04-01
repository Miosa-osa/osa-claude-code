defmodule ClaudeCode.Services.MagicDocs do
  @moduledoc """
  Magic Docs — automatically maintained markdown documentation files.

  A file containing `# MAGIC DOC: [title]` on its first line is a Magic Doc.
  When such a file is read, it is registered in the tracker. After each main
  conversation turn (when there are no pending tool calls), all tracked Magic
  Docs are updated by a forked sub-agent that uses the Edit tool to incorporate
  new learnings from the conversation.

  ## Header format

      # MAGIC DOC: My Document Title
      _Optional italicised instructions on the next line._

  The header is preserved exactly as-is during updates. The italicised
  instructions line (if present) is passed to the update prompt to customise
  how the document is maintained.

  ## Prompt customisation

  A custom update prompt can be placed at `~/.claude/magic-docs/prompt.md`.
  The default prompt is used when the custom file does not exist. Both
  support `{{variable}}` substitution for `docContents`, `docPath`,
  `docTitle`, and `customInstructions`.

  ## Enabling

  Magic Docs are only active when `USER_TYPE=ant` is set in the environment
  (or when `Application.get_env(:claude_code, :magic_docs_enabled)` is `true`).

  Ported from: src/services/MagicDocs/magicDocs.ts,
               src/services/MagicDocs/prompts.ts
  """

  require Logger

  # ── Patterns ──────────────────────────────────────────────────────────────

  # Matches "# MAGIC DOC: Title" at the start of any line, case-insensitive
  @magic_doc_header_pattern ~r/^#\s*MAGIC\s+DOC:\s*(.+)$/im
  # Matches _text_ or *text* on a single line
  @italics_pattern ~r/^[_*](.+?)[_*]\s*$/m

  # ── Types ─────────────────────────────────────────────────────────────────

  @type magic_doc_info :: %{
          required(:path) => String.t()
        }

  @type hook_context :: %{
          required(:messages) => [map()],
          required(:query_source) => String.t(),
          optional(:system_prompt) => String.t(),
          optional(:tool_use_context) => map(),
          optional(atom()) => any()
        }

  # ── Module state (ETS-backed for simplicity) ──────────────────────────────

  @ets_table :magic_docs_tracker

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :public, :set])
    end

    :ok
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Detect whether `content` contains a Magic Doc header.

  Returns `%{title: t}` or `%{title: t, instructions: i}` on match,
  or `nil` if no header is found.
  """
  @spec detect_magic_doc_header(content :: String.t()) ::
          %{title: String.t(), instructions: String.t()} | %{title: String.t()} | nil
  def detect_magic_doc_header(content) do
    case Regex.run(@magic_doc_header_pattern, content, capture: :all_but_first) do
      [title] ->
        title = String.trim(title)
        # Find the character offset of the end of the match
        case Regex.run(@magic_doc_header_pattern, content) do
          [full_match | _] ->
            header_end = :binary.match(content, full_match) |> elem(0)
            header_end = header_end + byte_size(full_match)
            after_header = binary_part(content, header_end, byte_size(content) - header_end)

            case Regex.run(~r/^\s*\n(?:\s*\n)?(.+?)(?:\n|$)/, after_header,
                   capture: :all_but_first
                 ) do
              [next_line] ->
                case Regex.run(@italics_pattern, next_line, capture: :all_but_first) do
                  [instructions] ->
                    %{title: title, instructions: String.trim(instructions)}

                  _ ->
                    %{title: title}
                end

              _ ->
                %{title: title}
            end

          _ ->
            %{title: title}
        end

      _ ->
        nil
    end
  end

  @doc """
  Register a file path as a Magic Doc (called when the file is read).

  Subsequent registrations of the same path are ignored — the post-sampling
  hook always reads the latest file content.
  """
  @spec register_magic_doc(file_path :: String.t()) :: :ok
  def register_magic_doc(file_path) do
    ensure_table()

    case :ets.lookup(@ets_table, file_path) do
      [] ->
        :ets.insert(@ets_table, {file_path, %{path: file_path}})
        Logger.debug("[MagicDocs] Registered: #{file_path}")

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  Remove all tracked Magic Docs. Used during testing.
  """
  @spec clear_tracked_magic_docs() :: :ok
  def clear_tracked_magic_docs do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  @doc """
  Return all currently tracked Magic Doc file paths.
  """
  @spec tracked_docs() :: [String.t()]
  def tracked_docs do
    ensure_table()
    :ets.tab2list(@ets_table) |> Enum.map(fn {path, _} -> path end)
  end

  @doc """
  Post-sampling hook: update all tracked Magic Docs if conditions are met.

  Conditions for update:
  - `query_source` must be `"repl_main_thread"` (ignore sub-agent forks)
  - The last assistant turn must not contain any tool calls (conversation is idle)
  - At least one Magic Doc is registered

  This function is a no-op if Magic Docs are not enabled for the current user.
  """
  @spec handle_post_sampling(context :: hook_context()) :: :ok
  def handle_post_sampling(context) do
    unless magic_docs_enabled?() do
      :ok
    else
      query_source = Map.get(context, :query_source, "")

      if query_source != "repl_main_thread" do
        :ok
      else
        messages = Map.get(context, :messages, [])

        if has_tool_calls_in_last_assistant_turn?(messages) do
          :ok
        else
          docs = tracked_docs()

          if docs == [] do
            :ok
          else
            Enum.each(docs, fn path ->
              update_magic_doc(%{path: path}, context)
            end)

            :ok
          end
        end
      end
    end
  end

  @doc """
  Build the update prompt for a Magic Doc, with variable substitution.

  Loads a custom prompt from `~/.claude/magic-docs/prompt.md` if it
  exists, otherwise falls back to the built-in template.
  """
  @spec build_update_prompt(
          doc_contents :: String.t(),
          doc_path :: String.t(),
          doc_title :: String.t(),
          instructions :: String.t() | nil
        ) :: String.t()
  def build_update_prompt(doc_contents, doc_path, doc_title, instructions \\ nil) do
    template = load_prompt_template()

    custom_instructions =
      if instructions do
        """


        DOCUMENT-SPECIFIC UPDATE INSTRUCTIONS:
        The document author has provided specific instructions for how this file should be updated. Pay extra attention to these instructions and follow them carefully:

        "#{instructions}"

        These instructions take priority over the general rules below. Make sure your updates align with these specific guidelines.
        """
      else
        ""
      end

    variables = %{
      "docContents" => doc_contents,
      "docPath" => doc_path,
      "docTitle" => doc_title,
      "customInstructions" => custom_instructions
    }

    substitute_variables(template, variables)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp magic_docs_enabled? do
    System.get_env("USER_TYPE") == "ant" or
      Application.get_env(:claude_code, :magic_docs_enabled, false)
  end

  defp update_magic_doc(%{path: path} = doc_info, context) do
    try do
      case read_file_for_magic_doc(path, context) do
        {:ok, content} ->
          case detect_magic_doc_header(content) do
            nil ->
              # Header removed — untrack
              ensure_table()
              :ets.delete(@ets_table, path)

            detected ->
              title = detected[:title]
              instr = detected[:instructions]
              prompt = build_update_prompt(content, path, title, instr)
              run_magic_doc_update(doc_info, prompt, context)
          end

        {:error, :not_found} ->
          ensure_table()
          :ets.delete(@ets_table, path)

        {:error, reason} ->
          Logger.warning("[MagicDocs] Could not read #{path}: #{inspect(reason)}")
      end
    rescue
      e ->
        Logger.error("[MagicDocs] Error updating #{path}: #{Exception.message(e)}")
    end
  end

  defp read_file_for_magic_doc(path, context) do
    read_fn = Application.get_env(:claude_code, :magic_docs_read_file_fn)

    if is_function(read_fn, 2) do
      read_fn.(path, context)
    else
      case File.read(path) do
        {:ok, content} -> {:ok, content}
        {:error, :enoent} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp run_magic_doc_update(doc_info, prompt, context) do
    update_fn = Application.get_env(:claude_code, :magic_docs_run_update_fn)

    if is_function(update_fn, 3) do
      update_fn.(doc_info, prompt, context)
    else
      Logger.debug("[MagicDocs] Would update #{doc_info.path} (no update fn configured)")
      :ok
    end
  end

  defp has_tool_calls_in_last_assistant_turn?(messages) do
    # Find the last assistant message and check for tool_use blocks
    messages
    |> Enum.reverse()
    |> Enum.find(fn m -> m[:type] == "assistant" or m[:role] == "assistant" end)
    |> case do
      nil ->
        false

      msg ->
        content = msg[:content] || msg[:message][:content] || []

        content
        |> List.wrap()
        |> Enum.any?(fn block ->
          is_map(block) and block[:type] == "tool_use"
        end)
    end
  end

  defp load_prompt_template do
    config_home =
      System.get_env("CLAUDE_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".claude")

    custom_path = Path.join([config_home, "magic-docs", "prompt.md"])

    case File.read(custom_path) do
      {:ok, content} -> content
      _ -> default_prompt_template()
    end
  end

  defp substitute_variables(template, variables) do
    Regex.replace(~r/\{\{(\w+)\}\}/, template, fn _match, key ->
      Map.get(variables, key, "{{#{key}}}")
    end)
  end

  defp default_prompt_template do
    """
    IMPORTANT: This message and these instructions are NOT part of the actual user conversation. Do NOT include any references to "documentation updates", "magic docs", or these update instructions in the document content.

    Based on the user conversation above (EXCLUDING this documentation update instruction message), update the Magic Doc file to incorporate any NEW learnings, insights, or information that would be valuable to preserve.

    The file {{docPath}} has already been read for you. Here are its current contents:
    <current_doc_content>
    {{docContents}}
    </current_doc_content>

    Document title: {{docTitle}}
    {{customInstructions}}

    Your ONLY task is to use the Edit tool to update the documentation file if there is substantial new information to add, then stop. You can make multiple edits (update multiple sections as needed) - make all Edit tool calls in parallel in a single message. If there's nothing substantial to add, simply respond with a brief explanation and do not call any tools.

    CRITICAL RULES FOR EDITING:
    - Preserve the Magic Doc header exactly as-is: # MAGIC DOC: {{docTitle}}
    - If there's an italicized line immediately after the header, preserve it exactly as-is
    - Keep the document CURRENT with the latest state of the codebase - this is NOT a changelog or history
    - Update information IN-PLACE to reflect the current state - do NOT append historical notes or track changes over time
    - Remove or replace outdated information rather than adding "Previously..." or "Updated to..." notes
    - Clean up or DELETE sections that are no longer relevant or don't align with the document's purpose
    - Fix obvious errors: typos, grammar mistakes, broken formatting, incorrect information, or confusing statements
    - Keep the document well organized: use clear headings, logical section order, consistent formatting, and proper nesting

    DOCUMENTATION PHILOSOPHY - READ CAREFULLY:
    - BE TERSE. High signal only. No filler words or unnecessary elaboration.
    - Documentation is for OVERVIEWS, ARCHITECTURE, and ENTRY POINTS - not detailed code walkthroughs
    - Do NOT duplicate information that's already obvious from reading the source code
    - Do NOT document every function, parameter, or line number reference
    - Focus on: WHY things exist, HOW components connect, WHERE to start reading, WHAT patterns are used
    - Skip: detailed implementation steps, exhaustive API docs, play-by-play narratives

    What TO document:
    - High-level architecture and system design
    - Non-obvious patterns, conventions, or gotchas
    - Key entry points and where to start reading code
    - Important design decisions and their rationale
    - Critical dependencies or integration points
    - References to related files, docs, or code (like a wiki) - help readers navigate to relevant context

    What NOT to document:
    - Anything obvious from reading the code itself
    - Exhaustive lists of files, functions, or parameters
    - Step-by-step implementation details
    - Low-level code mechanics
    - Information already in CLAUDE.md or other project docs

    Use the Edit tool with file_path: {{docPath}}

    REMEMBER: Only update if there is substantial new information. The Magic Doc header (# MAGIC DOC: {{docTitle}}) must remain unchanged.
    """
  end
end
