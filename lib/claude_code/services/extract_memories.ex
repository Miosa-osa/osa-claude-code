defmodule ClaudeCode.Services.ExtractMemories do
  @moduledoc """
  AI-powered memory extraction — identify what should be remembered from the
  current session transcript and write it to the auto-memory directory.

  Ported from:
  - src/services/extractMemories/extractMemories.ts
  - src/services/extractMemories/prompts.ts

  The extractor runs as a forked subagent at the end of each complete query
  loop (when the model produces a final response with no tool calls).  It
  uses the four-type taxonomy (user / feedback / project / reference) to
  classify memories.

  ## Mutual exclusion with the main agent

  When the main agent writes to memory files directly during its turn, the
  background extractor skips that range and advances its cursor past it.
  This prevents redundant or conflicting writes.

  ## Tool permissions

  The forked agent is allowed:
  - `Read`, `Grep`, `Glob` (unrestricted)
  - Read-only `Bash` commands (`ls`, `find`, `cat`, `stat`, `wc`, `head`,
    `tail`, and similar)
  - `Edit` / `Write` only for paths within the auto-memory directory

  All other tools are denied.
  """

  alias ClaudeCode.Memory.Scanner
  alias ClaudeCode.Memory.Types

  # ── Prompt builders ───────────────────────────────────────────────────────────

  @doc """
  Build the extraction prompt for auto-only memory (no team memory).

  `new_message_count` is the number of new model-visible messages since the
  last extraction cursor.  `existing_memories` is a pre-formatted manifest
  string (see `ClaudeCode.Memory.Scanner.format_memory_manifest/1`).
  """
  @spec build_extract_auto_only_prompt(
          new_message_count :: non_neg_integer(),
          existing_memories :: String.t(),
          skip_index :: boolean()
        ) :: String.t()
  def build_extract_auto_only_prompt(new_message_count, existing_memories, skip_index \\ false) do
    how_to_save = build_auto_only_how_to_save(skip_index)

    [
      opener(new_message_count, existing_memories),
      "",
      "If the user explicitly asks you to remember something, save it immediately as whichever type fits best. If they ask you to forget something, find and remove the relevant entry.",
      ""
    ] ++
      Types.types_section_individual() ++
      Types.what_not_to_save_section() ++
      [""] ++
      how_to_save
    |> Enum.join("\n")
  end

  @doc """
  Build the extraction prompt for combined auto + team memory.
  Falls back to `build_extract_auto_only_prompt/3` when team memory is not
  configured.
  """
  @spec build_extract_combined_prompt(
          new_message_count :: non_neg_integer(),
          existing_memories :: String.t(),
          skip_index :: boolean()
        ) :: String.t()
  def build_extract_combined_prompt(new_message_count, existing_memories, skip_index \\ false) do
    how_to_save = build_combined_how_to_save(skip_index)

    [
      opener(new_message_count, existing_memories),
      "",
      "If the user explicitly asks you to remember something, save it immediately as whichever type fits best. If they ask you to forget something, find and remove the relevant entry.",
      ""
    ] ++
      Types.types_section_combined() ++
      Types.what_not_to_save_section() ++
      ["- You MUST avoid saving sensitive data within shared team memories. For example, never save API keys or user credentials."] ++
      [""] ++
      how_to_save
    |> Enum.join("\n")
  end

  @doc """
  Scan and format the memory manifest for injection into the extraction prompt.
  Pre-injects the listing so the extraction agent doesn't spend a turn on `ls`.
  """
  @spec build_memory_manifest(String.t()) :: String.t()
  def build_memory_manifest(memory_dir) do
    memory_dir
    |> Scanner.scan_memory_files()
    |> Scanner.format_memory_manifest()
  end

  @doc """
  Returns true when any assistant message after `since_uuid` wrote to a path
  within the auto-memory directory.

  When this is true, the background extractor skips that range and advances
  its cursor, since the main agent already handled memory persistence.
  """
  @spec has_memory_writes_since?(messages :: list(), since_uuid :: String.t() | nil, memory_dir :: String.t()) ::
          boolean()
  def has_memory_writes_since?(messages, since_uuid, memory_dir) do
    start_found = since_uuid == nil

    Enum.reduce_while(messages, start_found, fn message, found ->
      cond do
        not found ->
          if Map.get(message, :uuid) == since_uuid do
            {:cont, true}
          else
            {:cont, false}
          end

        Map.get(message, :type) != :assistant ->
          {:cont, found}

        true ->
          content = get_in(message, [:message, :content]) || []

          has_write =
            Enum.any?(content, fn block ->
              case get_written_file_path(block) do
                nil -> false
                path -> String.starts_with?(path, memory_dir)
              end
            end)

          if has_write do
            {:halt, true}
          else
            {:cont, found}
          end
      end
    end)
  end

  @doc """
  Count model-visible messages (user and assistant types) since the given UUID.

  Falls back to counting all model-visible messages when the UUID is not found
  (e.g., removed by context compaction) to avoid permanently disabling
  extraction for the rest of the session.
  """
  @spec count_model_visible_messages_since(list(), String.t() | nil) :: non_neg_integer()
  def count_model_visible_messages_since(messages, nil) do
    Enum.count(messages, &model_visible?/1)
  end

  def count_model_visible_messages_since(messages, since_uuid) do
    messages
    |> Enum.reduce({false, 0}, fn message, {found, count} ->
      cond do
        not found and Map.get(message, :uuid) == since_uuid -> {true, count}
        not found -> {false, count}
        model_visible?(message) -> {true, count + 1}
        true -> {true, count}
      end
    end)
    |> then(fn {found, count} ->
      if found, do: count, else: Enum.count(messages, &model_visible?/1)
    end)
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp opener(new_message_count, existing_memories) do
    manifest =
      if existing_memories != "" do
        "\n\n## Existing memory files\n\n#{existing_memories}\n\nCheck this list before writing — update an existing file rather than creating a duplicate."
      else
        ""
      end

    """
    You are now acting as the memory extraction subagent. Analyze the most recent ~#{new_message_count} messages above and use them to update your persistent memory systems.

    Available tools: Read, Grep, Glob, read-only Bash (ls/find/cat/stat/wc/head/tail and similar), and Edit/Write for paths inside the memory directory only. Bash rm is not permitted. All other tools — MCP, Agent, write-capable Bash, etc — will be denied.

    You have a limited turn budget. Edit requires a prior Read of the same file, so the efficient strategy is: turn 1 — issue all Read calls in parallel for every file you might update; turn 2 — issue all Write/Edit calls in parallel. Do not interleave reads and writes across multiple turns.

    You MUST only use content from the last ~#{new_message_count} messages to update your persistent memories. Do not waste any turns attempting to investigate or verify that content further — no grepping source files, no reading code to confirm a pattern exists, no git commands.#{manifest}
    """
    |> String.trim_trailing()
  end

  defp build_auto_only_how_to_save(false = _skip_index) do
    [
      "## How to save memories",
      "",
      "Saving a memory is a two-step process:",
      "",
      "**Step 1** — write the memory to its own file (e.g., `user_role.md`, `feedback_testing.md`) using this frontmatter format:",
      ""
    ] ++
      Types.memory_frontmatter_example() ++
      [
        "",
        "**Step 2** — add a pointer to that file in `MEMORY.md`. `MEMORY.md` is an index, not a memory — each entry should be one line, under ~150 characters: `- [Title](file.md) — one-line hook`. It has no frontmatter. Never write memory content directly into `MEMORY.md`.",
        "",
        "- `MEMORY.md` is always loaded into your system prompt — lines after 200 will be truncated, so keep the index concise",
        "- Organize memory semantically by topic, not chronologically",
        "- Update or remove memories that turn out to be wrong or outdated",
        "- Do not write duplicate memories. First check if there is an existing memory you can update before writing a new one."
      ]
  end

  defp build_auto_only_how_to_save(true = _skip_index) do
    [
      "## How to save memories",
      "",
      "Write each memory to its own file (e.g., `user_role.md`, `feedback_testing.md`) using this frontmatter format:",
      ""
    ] ++
      Types.memory_frontmatter_example() ++
      [
        "",
        "- Organize memory semantically by topic, not chronologically",
        "- Update or remove memories that turn out to be wrong or outdated",
        "- Do not write duplicate memories. First check if there is an existing memory you can update before writing a new one."
      ]
  end

  defp build_combined_how_to_save(false = _skip_index) do
    [
      "## How to save memories",
      "",
      "Saving a memory is a two-step process:",
      "",
      "**Step 1** — write the memory to its own file in the chosen directory (private or team, per the type's scope guidance) using this frontmatter format:",
      ""
    ] ++
      Types.memory_frontmatter_example() ++
      [
        "",
        "**Step 2** — add a pointer to that file in the same directory's `MEMORY.md`. Each directory (private and team) has its own `MEMORY.md` index — each entry should be one line, under ~150 characters: `- [Title](file.md) — one-line hook`. They have no frontmatter. Never write memory content directly into a `MEMORY.md`.",
        "",
        "- Both `MEMORY.md` indexes are loaded into your system prompt — lines after 200 will be truncated, so keep them concise",
        "- Organize memory semantically by topic, not chronologically",
        "- Update or remove memories that turn out to be wrong or outdated",
        "- Do not write duplicate memories. First check if there is an existing memory you can update before writing a new one."
      ]
  end

  defp build_combined_how_to_save(true = _skip_index) do
    [
      "## How to save memories",
      "",
      "Write each memory to its own file in the chosen directory (private or team, per the type's scope guidance) using this frontmatter format:",
      ""
    ] ++
      Types.memory_frontmatter_example() ++
      [
        "",
        "- Organize memory semantically by topic, not chronologically",
        "- Update or remove memories that turn out to be wrong or outdated",
        "- Do not write duplicate memories. First check if there is an existing memory you can update before writing a new one."
      ]
  end

  defp model_visible?(%{type: :user}), do: true
  defp model_visible?(%{type: :assistant}), do: true
  defp model_visible?(_), do: false

  defp get_written_file_path(%{type: "tool_use", name: name, input: input})
       when name in ["Edit", "Write"] do
    case input do
      %{"file_path" => path} when is_binary(path) -> path
      _ -> nil
    end
  end

  defp get_written_file_path(_), do: nil
end
