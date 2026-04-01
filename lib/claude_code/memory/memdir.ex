defmodule ClaudeCode.Memory.Memdir do
  @moduledoc """
  Memory directory operations: load/save memory files, MEMORY.md index
  management, and behavioral prompt-text builders.

  Ported from: src/memdir/memdir.ts

  Key responsibilities:
  - Compute canonical memory directory paths (auto, project-scoped).
  - Ensure memory directories exist before the model tries to write.
  - Build the behavioral instruction text injected into the system prompt.
  - Truncate MEMORY.md content to the line and byte caps with a warning note.

  The session-level functions (`load_memory_prompt/1`) dispatch between
  individual-only and combined (auto + team) modes.
  """

  alias ClaudeCode.Memory.Types

  # ── Constants ────────────────────────────────────────────────────────────────

  @entrypoint_name "MEMORY.md"
  @max_entrypoint_lines 200
  # ~125 chars/line at 200 lines; catches long-line indexes that slip past the
  # line cap (p100 observed: 197 KB under 200 lines).
  @max_entrypoint_bytes 25_000

  @auto_mem_dirname "memory"
  @auto_mem_display_name "auto memory"

  @dir_exists_guidance "This directory already exists — write to it directly with the Write tool (do not run mkdir or check for its existence)."
  @dirs_exist_guidance "Both directories already exist — write to them directly with the Write tool (do not run mkdir or check for their existence)."

  # ── Types ────────────────────────────────────────────────────────────────────

  @type entrypoint_truncation :: %{
          content: String.t(),
          line_count: non_neg_integer(),
          byte_count: non_neg_integer(),
          was_line_truncated: boolean(),
          was_byte_truncated: boolean()
        }

  # ── Path helpers ─────────────────────────────────────────────────────────────

  @doc """
  Returns the base directory used for persistent memory storage.

  Resolution order:
  1. `CLAUDE_CODE_REMOTE_MEMORY_DIR` env var
  2. `~/.claude` (default config home)
  """
  @spec memory_base_dir() :: String.t()
  def memory_base_dir do
    System.get_env("CLAUDE_CODE_REMOTE_MEMORY_DIR") ||
      Path.join(System.user_home!(), ".claude")
  end

  @doc """
  Returns the auto-memory directory path for the given project root.

  Resolution order:
  1. `CLAUDE_COWORK_MEMORY_PATH_OVERRIDE` env var (Cowork space-scoped mount)
  2. `<memory_base>/projects/<sanitized-project-root>/memory/`
  """
  @spec auto_mem_path(String.t()) :: String.t()
  def auto_mem_path(project_root) do
    case System.get_env("CLAUDE_COWORK_MEMORY_PATH_OVERRIDE") do
      nil ->
        projects_dir = Path.join(memory_base_dir(), "projects")
        sanitized = sanitize_path(project_root)
        Path.join([projects_dir, sanitized, @auto_mem_dirname]) <> "/"

      override ->
        String.trim_trailing(override, "/") <> "/"
    end
  end

  @doc "Returns the MEMORY.md entrypoint path inside the given memory directory."
  @spec auto_mem_entrypoint(String.t()) :: String.t()
  def auto_mem_entrypoint(memory_dir) do
    Path.join(memory_dir, @entrypoint_name)
  end

  @doc "Returns the daily log file path for a given date (defaults to today)."
  @spec daily_log_path(String.t(), Date.t()) :: String.t()
  def daily_log_path(memory_dir, date \\ Date.utc_today()) do
    yyyy = String.pad_leading("#{date.year}", 4, "0")
    mm = String.pad_leading("#{date.month}", 2, "0")
    dd = String.pad_leading("#{date.day}", 2, "0")
    Path.join([memory_dir, "logs", yyyy, mm, "#{yyyy}-#{mm}-#{dd}.md"])
  end

  @doc "Returns true when `absolute_path` is within the auto-memory directory."
  @spec auto_mem_path?(String.t(), String.t()) :: boolean()
  def auto_mem_path?(project_root, absolute_path) do
    String.starts_with?(Path.expand(absolute_path), auto_mem_path(project_root))
  end

  # ── Directory management ──────────────────────────────────────────────────────

  @doc """
  Ensure a memory directory exists.  Idempotent — called from
  `load_memory_prompt/1` once per session so the model can always write
  without checking existence first.
  """
  @spec ensure_memory_dir_exists(String.t()) :: :ok
  def ensure_memory_dir_exists(memory_dir) do
    case File.mkdir_p(memory_dir) do
      :ok ->
        :ok

      {:error, reason} ->
        require Logger
        Logger.debug("ensure_memory_dir_exists failed for #{memory_dir}: #{inspect(reason)}")
        :ok
    end
  end

  # ── Entrypoint truncation ─────────────────────────────────────────────────────

  @doc """
  Truncate MEMORY.md content to the line AND byte caps, appending a warning
  that names which cap fired.

  Line-truncates first (natural boundary), then byte-truncates at the last
  newline before the cap so we don't cut mid-line.
  """
  @spec truncate_entrypoint_content(String.t()) :: entrypoint_truncation()
  def truncate_entrypoint_content(raw) do
    trimmed = String.trim(raw)
    content_lines = String.split(trimmed, "\n")
    line_count = length(content_lines)
    byte_count = byte_size(trimmed)

    was_line_truncated = line_count > @max_entrypoint_lines
    was_byte_truncated = byte_count > @max_entrypoint_bytes

    if not was_line_truncated and not was_byte_truncated do
      %{
        content: trimmed,
        line_count: line_count,
        byte_count: byte_count,
        was_line_truncated: false,
        was_byte_truncated: false
      }
    else
      after_line_truncation =
        if was_line_truncated do
          content_lines
          |> Enum.take(@max_entrypoint_lines)
          |> Enum.join("\n")
        else
          trimmed
        end

      truncated =
        if byte_size(after_line_truncation) > @max_entrypoint_bytes do
          cut_at = find_last_newline_before(after_line_truncation, @max_entrypoint_bytes)
          binary_part(after_line_truncation, 0, max(cut_at, @max_entrypoint_bytes))
        else
          after_line_truncation
        end

      reason =
        cond do
          was_byte_truncated and not was_line_truncated ->
            "#{format_file_size(byte_count)} (limit: #{format_file_size(@max_entrypoint_bytes)}) — index entries are too long"

          was_line_truncated and not was_byte_truncated ->
            "#{line_count} lines (limit: #{@max_entrypoint_lines})"

          true ->
            "#{line_count} lines and #{format_file_size(byte_count)}"
        end

      warning =
        "\n\n> WARNING: #{@entrypoint_name} is #{reason}. Only part of it was loaded. Keep index entries to one line under ~200 chars; move detail into topic files."

      %{
        content: truncated <> warning,
        line_count: line_count,
        byte_count: byte_count,
        was_line_truncated: was_line_truncated,
        was_byte_truncated: was_byte_truncated
      }
    end
  end

  # ── Prompt builders ───────────────────────────────────────────────────────────

  @doc """
  Build the typed-memory behavioral instructions for an individual (auto-only)
  memory directory, without MEMORY.md content.

  `extra_guidelines` is injected after the persistence-mechanisms section.
  When `skip_index` is true, the two-step save instructions are replaced by a
  simpler single-step variant (used by the `tengu_moth_copse` feature flag).
  """
  @spec build_memory_lines(String.t(), String.t(), keyword()) :: [String.t()]
  def build_memory_lines(display_name, memory_dir, opts \\ []) do
    extra_guidelines = Keyword.get(opts, :extra_guidelines, [])
    skip_index = Keyword.get(opts, :skip_index, false)

    how_to_save = build_how_to_save(skip_index)

    base = [
      "# #{display_name}",
      "",
      "You have a persistent, file-based memory system at `#{memory_dir}`. #{@dir_exists_guidance}",
      "",
      "You should build up this memory system over time so that future conversations can have a complete picture of who the user is, how they'd like to collaborate with you, what behaviors to avoid or repeat, and the context behind the work the user gives you.",
      "",
      "If the user explicitly asks you to remember something, save it immediately as whichever type fits best. If they ask you to forget something, find and remove the relevant entry.",
      ""
    ]

    base ++
      Types.types_section_individual() ++
      Types.what_not_to_save_section() ++
      [""] ++
      how_to_save ++
      [""] ++
      Types.when_to_access_section() ++
      [""] ++
      Types.trusting_recall_section() ++
      [""] ++
      [
        "## Memory and other forms of persistence",
        "Memory is one of several persistence mechanisms available to you as you assist the user in a given conversation. The distinction is often that memory can be recalled in future conversations and should not be used for persisting information that is only useful within the scope of the current conversation.",
        "- When to use or update a plan instead of memory: If you are about to start a non-trivial implementation task and would like to reach alignment with the user on your approach you should use a Plan rather than saving this information to memory. Similarly, if you already have a plan within the conversation and you have changed your approach persist that change by updating the plan rather than saving a memory.",
        "- When to use or update tasks instead of memory: When you need to break your work in current conversation into discrete steps or keep track of your progress use tasks instead of saving to memory. Tasks are great for persisting information about the work that needs to be done in the current conversation, but memory should be reserved for information that will be useful in future conversations."
      ] ++
      extra_guidelines ++
      [""]
  end

  @doc """
  Build the memory prompt with MEMORY.md content included.

  Reads the entrypoint file synchronously; falls back to an empty-state
  message when the file does not yet exist.  Used by agent memory (which has
  no equivalent of `getClaudeMds()`).
  """
  @spec build_memory_prompt(String.t(), String.t(), keyword()) :: String.t()
  def build_memory_prompt(display_name, memory_dir, opts \\ []) do
    entrypoint = Path.join(memory_dir, @entrypoint_name)
    entrypoint_content = read_file_safe(entrypoint)

    lines = build_memory_lines(display_name, memory_dir, opts)

    appended =
      if String.trim(entrypoint_content) != "" do
        t = truncate_entrypoint_content(entrypoint_content)
        lines ++ ["## #{@entrypoint_name}", "", t.content]
      else
        lines ++
          [
            "## #{@entrypoint_name}",
            "",
            "Your #{@entrypoint_name} is currently empty. When you save new memories, they will appear here."
          ]
      end

    Enum.join(appended, "\n")
  end

  @doc """
  Load the unified memory prompt for inclusion in the system prompt.

  Dispatches to:
  - `nil` when auto memory is disabled.
  - The combined prompt builder when team memory is enabled.
  - `build_memory_lines/3` for auto-only mode.
  """
  @spec load_memory_prompt(String.t(), keyword()) :: String.t() | nil
  def load_memory_prompt(project_root, opts \\ []) do
    auto_enabled = auto_memory_enabled?()
    skip_index = Keyword.get(opts, :skip_index, false)
    extra_guidelines = Keyword.get(opts, :extra_guidelines, [])
    team_memory_enabled = Keyword.get(opts, :team_memory_enabled, false)
    team_dir = Keyword.get(opts, :team_dir)

    cond do
      not auto_enabled ->
        nil

      team_memory_enabled and team_dir != nil ->
        auto_dir = auto_mem_path(project_root)
        ensure_memory_dir_exists(team_dir)
        build_combined_memory_prompt(auto_dir, team_dir, extra_guidelines: extra_guidelines, skip_index: skip_index)

      true ->
        auto_dir = auto_mem_path(project_root)
        ensure_memory_dir_exists(auto_dir)
        build_memory_lines(
          @auto_mem_display_name,
          auto_dir,
          extra_guidelines: extra_guidelines,
          skip_index: skip_index
        )
        |> Enum.join("\n")
    end
  end

  @doc """
  Build the combined memory prompt when both auto memory and team memory are
  enabled.  Ported from: src/memdir/teamMemPrompts.ts
  """
  @spec build_combined_memory_prompt(String.t(), String.t(), keyword()) :: String.t()
  def build_combined_memory_prompt(auto_dir, team_dir, opts \\ []) do
    extra_guidelines = Keyword.get(opts, :extra_guidelines, [])
    skip_index = Keyword.get(opts, :skip_index, false)

    how_to_save = build_combined_how_to_save(skip_index)

    lines =
      [
        "# Memory",
        "",
        "You have a persistent, file-based memory system with two directories: a private directory at `#{auto_dir}` and a shared team directory at `#{team_dir}`. #{@dirs_exist_guidance}",
        "",
        "You should build up this memory system over time so that future conversations can have a complete picture of who the user is, how they'd like to collaborate with you, what behaviors to avoid or repeat, and the context behind the work the user gives you.",
        "",
        "If the user explicitly asks you to remember something, save it immediately as whichever type fits best. If they ask you to forget something, find and remove the relevant entry.",
        "",
        "## Memory scope",
        "",
        "There are two scope levels:",
        "",
        "- private: memories that are private between you and the current user. They persist across conversations with only this specific user and are stored at the root `#{auto_dir}`.",
        "- team: memories that are shared with and contributed by all of the users who work within this project directory. Team memories are synced at the beginning of every session and they are stored at `#{team_dir}`."
      ] ++
        [""] ++
        Types.types_section_combined() ++
        Types.what_not_to_save_section() ++
        ["- You MUST avoid saving sensitive data within shared team memories. For example, never save API keys or user credentials."] ++
        [""] ++
        how_to_save ++
        [""] ++
        [
          "## When to access memories",
          "- When memories (personal or team) seem relevant, or the user references prior work with them or others in their organization.",
          "- You MUST access memory when the user explicitly asks you to check, recall, or remember.",
          "- If the user says to *ignore* or *not use* memory: proceed as if MEMORY.md were empty. Do not apply remembered facts, cite, compare against, or mention memory content.",
          Types.memory_drift_caveat()
        ] ++
        [""] ++
        Types.trusting_recall_section() ++
        [""] ++
        [
          "## Memory and other forms of persistence",
          "Memory is one of several persistence mechanisms available to you as you assist the user in a given conversation. The distinction is often that memory can be recalled in future conversations and should not be used for persisting information that is only useful within the scope of the current conversation.",
          "- When to use or update a plan instead of memory: If you are about to start a non-trivial implementation task and would like to reach alignment with the user on your approach you should use a Plan rather than saving this information to memory. Similarly, if you already have a plan within the conversation and you have changed your approach persist that change by updating the plan rather than saving a memory.",
          "- When to use or update tasks instead of memory: When you need to break your work in current conversation into discrete steps or keep track of your progress use tasks instead of saving to memory. Tasks are great for persisting information about the work that needs to be done in the current conversation, but memory should be reserved for information that will be useful in future conversations."
        ] ++
        extra_guidelines ++
        [""]

    Enum.join(lines, "\n")
  end

  # ── Accessors ────────────────────────────────────────────────────────────────

  @doc "The MEMORY.md filename constant."
  @spec entrypoint_name() :: String.t()
  def entrypoint_name, do: @entrypoint_name

  @doc "Maximum entrypoint lines before truncation."
  @spec max_entrypoint_lines() :: pos_integer()
  def max_entrypoint_lines, do: @max_entrypoint_lines

  @doc "The shared directory-exists guidance string."
  @spec dir_exists_guidance() :: String.t()
  def dir_exists_guidance, do: @dir_exists_guidance

  @doc "The dual-directory-exists guidance string."
  @spec dirs_exist_guidance() :: String.t()
  def dirs_exist_guidance, do: @dirs_exist_guidance

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp auto_memory_enabled? do
    disable_var = System.get_env("CLAUDE_CODE_DISABLE_AUTO_MEMORY")

    cond do
      disable_var in ["1", "true", "yes"] -> false
      disable_var in ["0", "false", "no"] -> true
      System.get_env("CLAUDE_CODE_SIMPLE") in ["1", "true"] -> false
      true -> true
    end
  end

  defp build_how_to_save(false = _skip_index) do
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
        "**Step 2** — add a pointer to that file in `#{@entrypoint_name}`. `#{@entrypoint_name}` is an index, not a memory — each entry should be one line, under ~150 characters: `- [Title](file.md) — one-line hook`. It has no frontmatter. Never write memory content directly into `#{@entrypoint_name}`.",
        "",
        "- `#{@entrypoint_name}` is always loaded into your conversation context — lines after #{@max_entrypoint_lines} will be truncated, so keep the index concise",
        "- Keep the name, description, and type fields in memory files up-to-date with the content",
        "- Organize memory semantically by topic, not chronologically",
        "- Update or remove memories that turn out to be wrong or outdated",
        "- Do not write duplicate memories. First check if there is an existing memory you can update before writing a new one."
      ]
  end

  defp build_how_to_save(true = _skip_index) do
    [
      "## How to save memories",
      "",
      "Write each memory to its own file (e.g., `user_role.md`, `feedback_testing.md`) using this frontmatter format:",
      ""
    ] ++
      Types.memory_frontmatter_example() ++
      [
        "",
        "- Keep the name, description, and type fields in memory files up-to-date with the content",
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
        "**Step 2** — add a pointer to that file in the same directory's `#{@entrypoint_name}`. Each directory (private and team) has its own `#{@entrypoint_name}` index — each entry should be one line, under ~150 characters: `- [Title](file.md) — one-line hook`. They have no frontmatter. Never write memory content directly into a `#{@entrypoint_name}`.",
        "",
        "- Both `#{@entrypoint_name}` indexes are loaded into your conversation context — lines after #{@max_entrypoint_lines} will be truncated, so keep them concise",
        "- Keep the name, description, and type fields in memory files up-to-date with the content",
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
        "- Keep the name, description, and type fields in memory files up-to-date with the content",
        "- Organize memory semantically by topic, not chronologically",
        "- Update or remove memories that turn out to be wrong or outdated",
        "- Do not write duplicate memories. First check if there is an existing memory you can update before writing a new one."
      ]
  end

  defp find_last_newline_before(binary, max_bytes) do
    sub = binary_part(binary, 0, min(byte_size(binary), max_bytes))

    case :binary.match(sub, "\n", scope: {0, byte_size(sub)}) do
      :nomatch ->
        max_bytes

      _ ->
        # Walk backwards from max_bytes to find the last newline.
        find_last_newline_backwards(sub, byte_size(sub) - 1)
    end
  end

  defp find_last_newline_backwards(_binary, pos) when pos < 0, do: 0

  defp find_last_newline_backwards(binary, pos) do
    if binary_part(binary, pos, 1) == "\n" do
      pos
    else
      find_last_newline_backwards(binary, pos - 1)
    end
  end

  defp read_file_safe(path) do
    case File.read(path) do
      {:ok, content} -> content
      _ -> ""
    end
  end

  defp sanitize_path(path) do
    path
    |> String.replace(~r{[/\\]}, "_")
    |> String.replace(~r{[^a-zA-Z0-9_\-.]}, "_")
  end

  defp format_file_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_file_size(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_file_size(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MB"
end
