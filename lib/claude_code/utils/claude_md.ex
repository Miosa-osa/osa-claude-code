defmodule ClaudeCode.Utils.ClaudeMd do
  @moduledoc """
  CLAUDE.md loader — discovers, reads, and assembles instruction files.

  Ported from: src/utils/claudemd.ts

  ## Load order (lowest → highest priority)

  1. **Managed** — `/etc/claude-code/CLAUDE.md` + `rules/*.md`
     Global instructions for all users on a machine.

  2. **User** — `~/.claude/CLAUDE.md` + `rules/*.md`
     Private global instructions for all projects.

  3. **Project** — `CLAUDE.md` / `.claude/CLAUDE.md` / `.claude/rules/*.md`
     traversed from filesystem root down to cwd (closer to cwd = higher priority).

  4. **Local** — `CLAUDE.local.md` (gitignored per-project overrides)

  Files closer to the cwd are appended later and therefore take precedence in
  the assembled system prompt (the model pays more attention to later content).

  ## @include directives

  Memory files may include other files using `@path` syntax:

    @./relative/path
    @~/home/path
    @/absolute/path
    @bare-name  (treated as relative)

  Included files are inserted *before* the including file in the result list.
  Circular includes and includes that exceed `@max_include_depth` are silently
  skipped.

  Only text-based file extensions are allowed (binary files such as images or
  PDFs are ignored).

  ## Frontmatter path globs

  Files may carry YAML frontmatter with a `paths:` field.  Rules with path
  globs are "conditional rules" — they only apply when a file matching the
  glob is relevant to the current task.  This loader surfaces both the
  condition-free and conditional rule sets to callers.
  """

  require Logger

  alias ClaudeCode.Utils.Config

  # Maximum @include recursion depth — matches TS source.
  @max_include_depth 5

  # Recommended maximum character count for a single memory file.
  @max_memory_char_count 40_000

  @memory_instruction_prompt """
  Codebase and user instructions are shown below. Be sure to adhere to these \
  instructions. IMPORTANT: These instructions OVERRIDE any default behavior and \
  you MUST follow them exactly as written.\
  """

  # File extensions allowed for @include resolution (mirrors TEXT_FILE_EXTENSIONS).
  @text_extensions ~w(
    .md .txt .text
    .json .yaml .yml .toml .xml .csv
    .html .htm .css .scss .sass .less
    .js .ts .tsx .jsx .mjs .cjs .mts .cts
    .py .pyi .pyw .rb .erb .rake .go .rs
    .java .kt .kts .scala .c .cpp .cc .cxx
    .h .hpp .hxx .cs .swift .sh .bash .zsh
    .fish .ps1 .bat .cmd .env .ini .cfg .conf
    .config .properties .sql .graphql .gql .proto
    .vue .svelte .astro .ejs .hbs .pug .jade
    .php .pl .pm .lua .r .R .dart .ex .exs
    .erl .hrl .clj .cljs .cljc .edn .hs .lhs
    .elm .ml .mli .cmake .make .makefile .gradle
    .sbt .rst .adoc .asciidoc .org .tex .latex
    .lock .log .diff .patch
  )

  # ─────────────────────────────────────────────────────────────────────────────
  # Types
  # ─────────────────────────────────────────────────────────────────────────────

  @type memory_type :: :managed | :user | :project | :local | :auto_mem

  @type memory_file_info :: %{
          path: String.t(),
          type: memory_type(),
          content: String.t(),
          parent: String.t() | nil,
          # Glob patterns from frontmatter `paths:` field
          globs: [String.t()] | nil,
          # True when content was transformed (stripped comments, frontmatter, etc.)
          content_differs_from_disk: boolean(),
          # Original disk bytes when content_differs_from_disk is true
          raw_content: String.t() | nil
        }

  # ─────────────────────────────────────────────────────────────────────────────
  # Public API
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Load all CLAUDE.md memory files in priority order.

  Returns a list of `memory_file_info` maps, lowest priority first.

  When `force_include_external` is false (the default), @include targets
  outside the current working directory tree are silently skipped unless
  the project config has `has_claude_md_external_includes_approved: true`.
  """
  @spec get_memory_files(boolean()) :: [memory_file_info()]
  def get_memory_files(force_include_external \\ false) do
    processed = :ets.new(:processed_paths, [:set, :private])
    result = []

    project_cfg = Config.get_project_config()
    include_external = force_include_external or project_cfg.has_claude_md_external_includes_approved

    result =
      result
      |> load_managed(processed, include_external)
      |> load_user(processed)
      |> load_project_and_local(processed, include_external)

    :ets.delete(processed)
    result
  end

  @doc """
  Assemble all memory files into a single string ready for system-prompt injection.

  Returns an empty string when there are no memory files.
  """
  @spec get_claude_mds([memory_file_info()], (memory_type() -> boolean()) | nil) :: String.t()
  def get_claude_mds(memory_files, filter_fn \\ nil) do
    memories =
      memory_files
      |> Enum.filter(fn f ->
        is_nil(filter_fn) or filter_fn.(f.type)
      end)
      |> Enum.flat_map(fn f ->
        if f.content != "" do
          description = type_description(f.type)
          content = String.trim(f.content)
          ["Contents of #{f.path}#{description}:\n\n#{content}"]
        else
          []
        end
      end)

    if memories == [] do
      ""
    else
      "#{@memory_instruction_prompt}\n\n#{Enum.join(memories, "\n\n")}"
    end
  end

  @doc """
  Filter out memory files that should not be injected into the system prompt.

  AutoMem / TeamMem files are surfaced via attachments when the feature is
  active and therefore excluded from the assembled system-prompt string.
  Callers that need "what's actually in context" should pipe through this.
  """
  @spec filter_injected_memory_files([memory_file_info()]) :: [memory_file_info()]
  def filter_injected_memory_files(files) do
    # When tengu_moth_copse is on in the TS source, AutoMem is excluded.
    # In this port we keep all types by default; callers may override.
    files
  end

  @doc """
  Return memory files whose content exceeds the recommended character limit.
  """
  @spec get_large_memory_files([memory_file_info()]) :: [memory_file_info()]
  def get_large_memory_files(files) do
    Enum.filter(files, &(String.length(&1.content) > @max_memory_char_count))
  end

  @doc """
  Process a single memory file at `file_path`, recursively following @include
  directives up to `@max_include_depth`.

  Returns a list of `memory_file_info` maps (includes-first, then the file
  itself — mirrors the TS source ordering).
  """
  @spec process_memory_file(
          String.t(),
          memory_type(),
          :ets.tid(),
          boolean(),
          non_neg_integer(),
          String.t() | nil
        ) :: [memory_file_info()]
  def process_memory_file(file_path, type, processed, include_external, depth \\ 0, parent \\ nil) do
    normalized = normalize_path_for_comparison(file_path)

    if :ets.member(processed, normalized) or depth >= @max_include_depth do
      []
    else
      :ets.insert(processed, {normalized, true})

      case safely_read_memory_file(file_path, type) do
        nil ->
          []

        {content, raw_content, globs, include_paths} ->
          content_differs = content != raw_content

          info = %{
            path: file_path,
            type: type,
            content: content,
            parent: parent,
            globs: globs,
            content_differs_from_disk: content_differs,
            raw_content: if(content_differs, do: raw_content, else: nil)
          }

          # Process includes first (they precede the including file in the list)
          included =
            include_paths
            |> Enum.flat_map(fn inc_path ->
              is_external = not path_in_working_dir(inc_path)

              if is_external and not include_external do
                []
              else
                process_memory_file(
                  inc_path,
                  type,
                  processed,
                  include_external,
                  depth + 1,
                  file_path
                )
              end
            end)

          included ++ [info]
      end
    end
  end

  @doc """
  Process all `.md` files in a rules directory.

  `conditional_rule: true`  — return only files with frontmatter glob patterns.
  `conditional_rule: false` — return only files without frontmatter glob patterns.
  """
  @spec process_md_rules(
          String.t(),
          memory_type(),
          :ets.tid(),
          boolean(),
          boolean()
        ) :: [memory_file_info()]
  def process_md_rules(rules_dir, type, processed, include_external, conditional_rule) do
    case File.ls(rules_dir) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.flat_map(fn name ->
          entry_path = Path.join(rules_dir, name)

          cond do
            File.dir?(entry_path) ->
              process_md_rules(entry_path, type, processed, include_external, conditional_rule)

            String.ends_with?(name, ".md") ->
              files = process_memory_file(entry_path, type, processed, include_external)

              Enum.filter(files, fn f ->
                if conditional_rule, do: not is_nil(f.globs), else: is_nil(f.globs)
              end)

            true ->
              []
          end
        end)

      {:error, _} ->
        []
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Loading phases
  # ─────────────────────────────────────────────────────────────────────────────

  defp load_managed(acc, processed, include_external) do
    managed_path = Config.memory_path(:managed)

    managed_files =
      process_memory_file(managed_path, :managed, processed, include_external)

    rules_files =
      process_md_rules(
        Config.managed_claude_rules_dir(),
        :managed,
        processed,
        include_external,
        false
      )

    acc ++ managed_files ++ rules_files
  end

  defp load_user(acc, processed) do
    user_path = Config.memory_path(:user)
    user_files = process_memory_file(user_path, :user, processed, true)

    rules_files =
      process_md_rules(
        Config.user_claude_rules_dir(),
        :user,
        processed,
        true,
        false
      )

    acc ++ user_files ++ rules_files
  end

  defp load_project_and_local(acc, processed, include_external) do
    cwd =
      case File.cwd() do
        {:ok, d} -> d
        _ -> System.user_home!()
      end

    # Build dir list from root → cwd (reversed walk from cwd to root)
    dirs = dirs_from_root_to_cwd(cwd)

    Enum.reduce(dirs, acc, fn dir, result ->
      project_files = load_project_dir(dir, processed, include_external)
      local_files = load_local_file(dir, processed, include_external)
      result ++ project_files ++ local_files
    end)
  end

  defp load_project_dir(dir, processed, include_external) do
    claude_md = Path.join(dir, "CLAUDE.md")
    dot_claude_md = Path.join(dir, ".claude/CLAUDE.md")
    rules_dir = Path.join(dir, ".claude/rules")

    process_memory_file(claude_md, :project, processed, include_external) ++
      process_memory_file(dot_claude_md, :project, processed, include_external) ++
      process_md_rules(rules_dir, :project, processed, include_external, false)
  end

  defp load_local_file(dir, processed, include_external) do
    local_path = Path.join(dir, "CLAUDE.local.md")
    process_memory_file(local_path, :local, processed, include_external)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # File reading & content processing
  # ─────────────────────────────────────────────────────────────────────────────

  # Returns {processed_content, raw_content, globs, include_paths} or nil.
  defp safely_read_memory_file(file_path, type) do
    ext = Path.extname(file_path) |> String.downcase()

    if ext != "" and ext not in @text_extensions do
      Logger.debug("[ClaudeMd] Skipping non-text file: #{file_path}")
      nil
    else
      case File.read(file_path) do
        {:ok, raw} ->
          parse_memory_file_content(raw, file_path, type)

        {:error, :enoent} ->
          nil

        {:error, reason} ->
          Logger.warning("[ClaudeMd] Could not read #{file_path}: #{inspect(reason)}")
          nil
      end
    end
  end

  # Returns {content, raw_content, globs, include_paths} or nil when empty.
  defp parse_memory_file_content(raw_content, file_path, _type) do
    # Strip BOM
    raw_content = String.trim_leading(raw_content, "\uFEFF")

    {content_without_frontmatter, globs} = parse_frontmatter_paths(raw_content)

    content_after_comments = strip_html_comments(content_without_frontmatter)

    include_paths = extract_include_paths(content_after_comments, file_path)

    final_content = String.trim(content_after_comments)

    if final_content == "" do
      nil
    else
      {final_content, raw_content, globs, include_paths}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Frontmatter parsing
  # ─────────────────────────────────────────────────────────────────────────────

  # Parse optional YAML frontmatter (--- ... ---) and return {content, globs | nil}.
  defp parse_frontmatter_paths(raw) do
    case String.split(raw, ~r/^---\s*\n/m, parts: 3) do
      ["", frontmatter, rest] ->
        globs = extract_paths_from_frontmatter(frontmatter)
        {rest, globs}

      _ ->
        {raw, nil}
    end
  end

  defp extract_paths_from_frontmatter(frontmatter) do
    case Regex.run(~r/^paths:\s*(.+)$/m, frontmatter) do
      [_, paths_str] ->
        patterns =
          paths_str
          |> String.split(",")
          |> Enum.map(&String.trim/1)
          |> Enum.map(fn p ->
            # Remove /** suffix (ignore library treats 'path' as recursive)
            if String.ends_with?(p, "/**"), do: String.slice(p, 0..-4//1), else: p
          end)
          |> Enum.reject(&(&1 == "" or &1 == "**"))

        if patterns == [], do: nil, else: patterns

      nil ->
        nil
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # HTML comment stripping
  # ─────────────────────────────────────────────────────────────────────────────

  # Strip block-level <!-- ... --> comments. Unclosed comments are left intact.
  defp strip_html_comments(content) do
    Regex.replace(~r/<!--[\s\S]*?-->/, content, "")
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # @include path extraction
  # ─────────────────────────────────────────────────────────────────────────────

  defp extract_include_paths(content, base_file_path) do
    base_dir = Path.dirname(base_file_path)

    # Match @path patterns — skip code blocks and inline code.
    # The regex mirrors extractIncludePathsFromTokens in the TS source.
    content
    |> remove_code_blocks()
    |> then(fn stripped ->
      Regex.scan(~r/(?:^|\s)@((?:[^\s\\]|\\ )+)/m, stripped)
      |> Enum.flat_map(fn
        [_, path] -> [path]
        _ -> []
      end)
    end)
    |> Enum.map(&String.replace(&1, "\\ ", " "))
    |> Enum.map(&strip_fragment/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.filter(&valid_include_path?/1)
    |> Enum.map(&resolve_include_path(&1, base_dir))
    |> Enum.uniq()
  end

  # Remove fenced code blocks (``` ... ``` and ~~~ ... ~~~) and inline `code`
  # so that @paths inside code are not treated as includes.
  defp remove_code_blocks(content) do
    content
    |> String.replace(~r/```[\s\S]*?```/, "")
    |> String.replace(~r/~~~[\s\S]*?~~~/, "")
    |> String.replace(~r/`[^`]+`/, "")
  end

  defp strip_fragment(path) do
    case String.split(path, "#", parts: 2) do
      [p, _] -> p
      [p] -> p
    end
  end

  defp valid_include_path?(path) do
    String.starts_with?(path, "./") or
      String.starts_with?(path, "~/") or
      (String.starts_with?(path, "/") and path != "/") or
      Regex.match?(~r/^[a-zA-Z0-9._-]/, path)
  end

  defp resolve_include_path("~/" <> rest, _base_dir) do
    Path.join(System.user_home!(), rest) |> Path.expand()
  end

  defp resolve_include_path("/" <> _ = abs, _base_dir), do: Path.expand(abs)

  defp resolve_include_path(rel, base_dir) do
    Path.expand(rel, base_dir)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Helpers
  # ─────────────────────────────────────────────────────────────────────────────

  # Walk from cwd up to filesystem root, collecting dirs; reverse so the
  # result goes root → cwd (same ordering as the TS source's dirs.reverse()).
  defp dirs_from_root_to_cwd(cwd) do
    cwd
    |> Stream.unfold(fn
      nil ->
        nil

      dir ->
        parent = Path.dirname(dir)
        if parent == dir, do: nil, else: {dir, parent}
    end)
    |> Enum.to_list()
    |> Enum.reverse()
  end

  defp path_in_working_dir(path) do
    case File.cwd() do
      {:ok, cwd} -> String.starts_with?(Path.expand(path), cwd)
      _ -> false
    end
  end

  # Case-insensitive normalisation for comparison (handles Windows drive letters).
  defp normalize_path_for_comparison(path) do
    path |> Path.expand() |> String.downcase()
  end

  defp type_description(:project), do: " (project instructions, checked into the codebase)"
  defp type_description(:local), do: " (user's private project instructions, not checked in)"
  defp type_description(:auto_mem), do: " (user's auto-memory, persists across conversations)"
  defp type_description(_), do: " (user's private global instructions for all projects)"
end
