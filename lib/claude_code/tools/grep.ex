defmodule ClaudeCode.Tools.Grep do
  @moduledoc """
  Content search using ripgrep (with a pure-Elixir fallback).

  Ported from: src/tools/GrepTool/GrepTool.ts

  ## Output modes

  - `files_with_matches` (default) — returns a list of files that contain at
    least one match.  Results are sorted by modification time.
  - `content` — returns the matching lines themselves (with optional context
    lines `-A`, `-B`, `-C`).
  - `count` — returns per-file match counts and a grand total.

  ## Key behaviours

  - Ripgrep is used when available; a pure-Elixir regex fallback activates when
    `rg` is not on the PATH.
  - VCS directories (`.git`, `.svn`, `.hg`, etc.) are always excluded.
  - Long lines (>500 chars) are truncated to avoid base64/minified noise.
  - A `head_limit` (default 250) caps the number of output lines / entries.
    Pass `0` for unlimited.
  - An `offset` parameter skips the first N results for pagination.
  - Multiline mode (`multiline: true`) enables patterns that span newlines.
  - File-type filtering (`type`) and glob filtering (`glob`) are both supported.
  - Read-only and concurrency-safe.
  """

  use ClaudeCode.Tool

  @default_head_limit 250
  @max_line_length 500

  @vcs_dirs ~w[.git .svn .hg .bzr .jj .sl]

  # ── Required callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Grep"

  @impl ClaudeCode.Tool
  def description do
    """
    A powerful search tool built on ripgrep

      Usage:
      - ALWAYS use Grep for search tasks. NEVER invoke `grep` or `rg` as a Bash command. \
    The Grep tool has been optimized for correct permissions and access.
      - Supports full regex syntax (e.g., "log.*Error", "function\\s+\\w+")
      - Filter files with glob parameter (e.g., "*.js", "**/*.tsx") or type parameter \
    (e.g., "js", "py", "rust")
      - Output modes: "content" shows matching lines, "files_with_matches" shows only file \
    paths (default), "count" shows match counts
      - Use Agent tool for open-ended searches requiring multiple rounds
      - Pattern syntax: Uses ripgrep (not grep) - literal braces need escaping \
    (use `interface\\{\\}` to find `interface{}` in Go code)
      - Multiline matching: By default patterns match within single lines only. For \
    cross-line patterns like `struct \\{[\\s\\S]*?field`, use `multiline: true`
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "pattern" => %{
          "type" => "string",
          "description" => "The regular expression pattern to search for in file contents"
        },
        "path" => %{
          "type" => "string",
          "description" =>
            "File or directory to search in (rg PATH). Defaults to current working directory."
        },
        "glob" => %{
          "type" => "string",
          "description" =>
            "Glob pattern to filter files (e.g. \"*.js\", \"*.{ts,tsx}\") - maps to rg --glob"
        },
        "output_mode" => %{
          "type" => "string",
          "enum" => ["content", "files_with_matches", "count"],
          "description" =>
            "Output mode: \"content\" shows matching lines (supports -A/-B/-C context, " <>
              "-n line numbers, head_limit), \"files_with_matches\" shows file paths (supports " <>
              "head_limit), \"count\" shows match counts (supports head_limit). Defaults to " <>
              "\"files_with_matches\"."
        },
        "-B" => %{
          "type" => "integer",
          "description" =>
            "Number of lines to show before each match (rg -B). " <>
              "Requires output_mode: \"content\", ignored otherwise."
        },
        "-A" => %{
          "type" => "integer",
          "description" =>
            "Number of lines to show after each match (rg -A). " <>
              "Requires output_mode: \"content\", ignored otherwise."
        },
        "-C" => %{
          "type" => "integer",
          "description" => "Alias for context."
        },
        "context" => %{
          "type" => "integer",
          "description" =>
            "Number of lines to show before and after each match (rg -C). " <>
              "Requires output_mode: \"content\", ignored otherwise."
        },
        "-n" => %{
          "type" => "boolean",
          "description" =>
            "Show line numbers in output (rg -n). " <>
              "Requires output_mode: \"content\", ignored otherwise. Defaults to true."
        },
        "-i" => %{
          "type" => "boolean",
          "description" => "Case insensitive search (rg -i)"
        },
        "type" => %{
          "type" => "string",
          "description" =>
            "File type to search (rg --type). Common types: js, py, rust, go, java, etc. " <>
              "More efficient than include for standard file types."
        },
        "head_limit" => %{
          "type" => "integer",
          "description" =>
            "Limit output to first N lines/entries, equivalent to \"| head -N\". " <>
              "Works across all output modes: content (limits output lines), " <>
              "files_with_matches (limits file paths), count (limits count entries). " <>
              "Defaults to #{@default_head_limit} when unspecified. " <>
              "Pass 0 for unlimited (use sparingly — large result sets waste context)."
        },
        "offset" => %{
          "type" => "integer",
          "description" =>
            "Skip first N lines/entries before applying head_limit, equivalent to " <>
              "\"| tail -n +N | head -N\". Works across all output modes. Defaults to 0."
        },
        "multiline" => %{
          "type" => "boolean",
          "description" =>
            "Enable multiline mode where . matches newlines and patterns can span lines " <>
              "(rg -U --multiline-dotall). Default: false."
        }
      },
      "required" => ["pattern"]
    }
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    pattern = Map.get(params, "pattern") || Map.get(params, :pattern, "")
    search_path = resolve_search_path(params, context)
    output_mode = Map.get(params, "output_mode") || Map.get(params, :output_mode, "files_with_matches")
    head_limit = parse_integer(Map.get(params, "head_limit") || Map.get(params, :head_limit))
    offset = parse_integer(Map.get(params, "offset") || Map.get(params, :offset)) || 0
    case_insensitive = truthy?(Map.get(params, "-i") || Map.get(params, :"-i", false))
    multiline = truthy?(Map.get(params, "multiline") || Map.get(params, :multiline, false))
    glob_pattern = Map.get(params, "glob") || Map.get(params, :glob)
    file_type = Map.get(params, "type") || Map.get(params, :type)

    # Context lines — -C / context take precedence over -A / -B
    ctx_c = parse_integer(Map.get(params, "-C") || Map.get(params, :"-C") ||
               Map.get(params, "context") || Map.get(params, :context))
    ctx_before = parse_integer(Map.get(params, "-B") || Map.get(params, :"-B"))
    ctx_after = parse_integer(Map.get(params, "-A") || Map.get(params, :"-A"))
    show_line_numbers = truthy?(Map.get(params, "-n") || Map.get(params, :"-n", true))

    search_opts = %{
      pattern: pattern,
      search_path: search_path,
      output_mode: output_mode,
      head_limit: head_limit,
      offset: offset,
      case_insensitive: case_insensitive,
      multiline: multiline,
      glob: glob_pattern,
      file_type: file_type,
      ctx_c: ctx_c,
      ctx_before: ctx_before,
      ctx_after: ctx_after,
      show_line_numbers: show_line_numbers
    }

    result =
      if ripgrep_available?() do
        run_ripgrep(search_opts)
      else
        run_elixir_grep(search_opts)
      end

    case result do
      {:ok, data} -> {:ok, ClaudeCode.Tool.ok_result(data)}
      {:error, _} = err -> err
    end
  end

  # ── Optional overrides ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    pattern = Map.get(params, "pattern") || Map.get(params, :pattern)
    search_path = Map.get(params, "path") || Map.get(params, :path)

    cond do
      !is_binary(pattern) or pattern == "" ->
        {:error, "pattern is required", 1}

      is_binary(search_path) and search_path != "" and
          not File.exists?(Path.expand(search_path)) ->
        {:error, "Path does not exist: #{search_path}", 2}

      true ->
        :ok
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(_params, _context), do: :allow

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "search file contents with regex, ripgrep, find text in files"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"pattern" => pattern, "path" => path}) do
    "#{pattern} in #{path}"
  end

  def to_auto_classifier_input(%{"pattern" => pattern}), do: pattern
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def get_path(%{"path" => path}) when is_binary(path) and path != "" do
    Path.expand(path)
  end

  def get_path(_), do: nil

  @impl ClaudeCode.Tool
  def strict?, do: true

  # ── Ripgrep execution ─────────────────────────────────────────────────────────

  defp ripgrep_available? do
    System.find_executable("rg") != nil
  end

  defp run_ripgrep(%{output_mode: mode} = opts) do
    args = build_rg_args(opts)

    case System.cmd("rg", args ++ [opts.search_path],
           stderr_to_stdout: false,
           cd: opts.search_path
         ) do
      {output, exit_code} when exit_code in [0, 1] ->
        # exit 0 = matches found, exit 1 = no matches (not an error)
        lines = if output == "", do: [], else: String.split(output, "\n", trim: true)
        format_rg_output(lines, mode, opts)

      {_output, exit_code} ->
        {:error, "ripgrep exited with code #{exit_code}"}
    end
  end

  defp build_rg_args(opts) do
    args = ["--hidden"]

    # Exclude VCS directories
    args =
      Enum.reduce(@vcs_dirs, args, fn dir, acc ->
        acc ++ ["--glob", "!#{dir}"]
      end)

    # Max column width to avoid base64/minified output
    args = args ++ ["--max-columns", Integer.to_string(@max_line_length)]

    # Multiline
    args = if opts.multiline, do: args ++ ["-U", "--multiline-dotall"], else: args

    # Case insensitive
    args = if opts.case_insensitive, do: args ++ ["-i"], else: args

    # Output mode flags
    args =
      case opts.output_mode do
        "files_with_matches" -> args ++ ["-l"]
        "count" -> args ++ ["-c"]
        _ -> args
      end

    # Line numbers in content mode
    args =
      if opts.output_mode == "content" and opts.show_line_numbers do
        args ++ ["-n"]
      else
        args
      end

    # Context lines (content mode only)
    args =
      if opts.output_mode == "content" do
        cond do
          opts.ctx_c != nil ->
            args ++ ["-C", Integer.to_string(opts.ctx_c)]

          opts.ctx_before != nil or opts.ctx_after != nil ->
            before_args = if opts.ctx_before, do: ["-B", Integer.to_string(opts.ctx_before)], else: []
            after_args = if opts.ctx_after, do: ["-A", Integer.to_string(opts.ctx_after)], else: []
            args ++ before_args ++ after_args

          true ->
            args
        end
      else
        args
      end

    # Pattern (prefix with -e if it starts with a dash to avoid flag interpretation)
    args =
      if String.starts_with?(opts.pattern, "-") do
        args ++ ["-e", opts.pattern]
      else
        args ++ [opts.pattern]
      end

    # File type filter
    args = if opts.file_type, do: args ++ ["--type", opts.file_type], else: args

    # Glob filter
    args =
      if opts.glob do
        parse_glob_patterns(opts.glob)
        |> Enum.reduce(args, fn g, acc -> acc ++ ["--glob", g] end)
      else
        args
      end

    args
  end

  defp parse_glob_patterns(glob_str) do
    glob_str
    |> String.split(~r/\s+/, trim: true)
    |> Enum.flat_map(fn raw ->
      if String.contains?(raw, "{") and String.contains?(raw, "}") do
        [raw]
      else
        raw |> String.split(",", trim: true)
      end
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp format_rg_output(lines, "files_with_matches", opts) do
    {sliced, applied_limit} = apply_head_limit(lines, opts.head_limit, opts.offset)

    sorted =
      sliced
      |> Enum.map(fn path ->
        mtime =
          case File.stat(path, time: :posix) do
            {:ok, %File.Stat{mtime: t}} -> t
            _ -> 0
          end

        {path, mtime}
      end)
      |> Enum.sort_by(fn {_p, t} -> t end, :desc)
      |> Enum.map(fn {path, _} -> relativize(path, opts.search_path) end)

    result = %{
      mode: "files_with_matches",
      filenames: sorted,
      num_files: length(sorted)
    }

    result =
      if applied_limit, do: Map.put(result, :applied_limit, applied_limit), else: result

    result =
      if opts.offset > 0, do: Map.put(result, :applied_offset, opts.offset), else: result

    {:ok, result}
  end

  defp format_rg_output(lines, "count", opts) do
    {sliced, applied_limit} = apply_head_limit(lines, opts.head_limit, opts.offset)

    relativized =
      Enum.map(sliced, fn line ->
        case String.split(line, ":", parts: 2) do
          [path, count] -> relativize(path, opts.search_path) <> ":" <> count
          _ -> line
        end
      end)

    {total_matches, file_count} =
      Enum.reduce(relativized, {0, 0}, fn line, {matches, files} ->
        case String.split(line, ":") |> List.last() |> Integer.parse() do
          {n, _} -> {matches + n, files + 1}
          _ -> {matches, files}
        end
      end)

    result = %{
      mode: "count",
      filenames: [],
      num_files: file_count,
      content: Enum.join(relativized, "\n"),
      num_matches: total_matches
    }

    result =
      if applied_limit, do: Map.put(result, :applied_limit, applied_limit), else: result

    result =
      if opts.offset > 0, do: Map.put(result, :applied_offset, opts.offset), else: result

    {:ok, result}
  end

  defp format_rg_output(lines, "content", opts) do
    {sliced, applied_limit} = apply_head_limit(lines, opts.head_limit, opts.offset)

    relativized =
      Enum.map(sliced, fn line ->
        case :binary.match(line, ":") do
          {pos, _} ->
            file_path = binary_part(line, 0, pos)
            rest = binary_part(line, pos, byte_size(line) - pos)
            relativize(file_path, opts.search_path) <> rest

          :nomatch ->
            line
        end
      end)

    result = %{
      mode: "content",
      filenames: [],
      num_files: 0,
      content: Enum.join(relativized, "\n"),
      num_lines: length(relativized)
    }

    result =
      if applied_limit, do: Map.put(result, :applied_limit, applied_limit), else: result

    result =
      if opts.offset > 0, do: Map.put(result, :applied_offset, opts.offset), else: result

    {:ok, result}
  end

  defp format_rg_output(lines, _mode, opts) do
    format_rg_output(lines, "files_with_matches", opts)
  end

  # ── Pure-Elixir fallback grep ─────────────────────────────────────────────────

  defp run_elixir_grep(%{output_mode: mode} = opts) do
    regex_opts =
      []
      |> then(fn o -> if opts.case_insensitive, do: [:caseless | o], else: o end)
      |> then(fn o -> if opts.multiline, do: [:multiline | o], else: o end)

    case Regex.compile(opts.pattern, Enum.join(regex_opts, "")) do
      {:error, {reason, _}} ->
        {:error, "Invalid regex pattern: #{reason}"}

      {:ok, regex} ->
        files = collect_files(opts.search_path, opts.glob, opts.file_type)

        case mode do
          "files_with_matches" ->
            matching =
              files
              |> Enum.filter(fn path ->
                case File.read(path) do
                  {:ok, content} -> Regex.match?(regex, content)
                  _ -> false
                end
              end)
              |> sort_by_mtime()

            {sliced, applied_limit} = apply_head_limit(matching, opts.head_limit, opts.offset)
            rel = Enum.map(sliced, &relativize(&1, opts.search_path))

            result = %{
              mode: "files_with_matches",
              filenames: rel,
              num_files: length(rel)
            }

            result =
              if applied_limit,
                do: Map.put(result, :applied_limit, applied_limit),
                else: result

            {:ok, result}

          "count" ->
            counts =
              Enum.map(files, fn path ->
                case File.read(path) do
                  {:ok, content} ->
                    count = length(Regex.scan(regex, content))
                    {path, count}

                  _ ->
                    {path, 0}
                end
              end)
              |> Enum.filter(fn {_path, count} -> count > 0 end)

            total = Enum.sum(Enum.map(counts, fn {_, c} -> c end))

            lines =
              Enum.map(counts, fn {path, count} ->
                relativize(path, opts.search_path) <> ":" <> Integer.to_string(count)
              end)

            {sliced, applied_limit} = apply_head_limit(lines, opts.head_limit, opts.offset)

            result = %{
              mode: "count",
              filenames: [],
              num_files: length(sliced),
              content: Enum.join(sliced, "\n"),
              num_matches: total
            }

            result =
              if applied_limit,
                do: Map.put(result, :applied_limit, applied_limit),
                else: result

            {:ok, result}

          _ ->
            # content mode
            content_lines =
              Enum.flat_map(files, fn path ->
                case File.read(path) do
                  {:ok, content} ->
                    file_lines = String.split(content, "\n")

                    file_lines
                    |> Enum.with_index(1)
                    |> Enum.filter(fn {line, _n} -> Regex.match?(regex, line) end)
                    |> Enum.map(fn {line, n} ->
                      rel = relativize(path, opts.search_path)

                      if opts.show_line_numbers do
                        "#{rel}:#{n}:#{line}"
                      else
                        "#{rel}:#{line}"
                      end
                    end)

                  _ ->
                    []
                end
              end)

            {sliced, applied_limit} =
              apply_head_limit(content_lines, opts.head_limit, opts.offset)

            result = %{
              mode: "content",
              filenames: [],
              num_files: 0,
              content: Enum.join(sliced, "\n"),
              num_lines: length(sliced)
            }

            result =
              if applied_limit,
                do: Map.put(result, :applied_limit, applied_limit),
                else: result

            {:ok, result}
        end
    end
  end

  defp collect_files(base_path, glob_pattern, file_type) do
    pattern =
      if glob_pattern do
        Path.join(base_path, glob_pattern)
      else
        Path.join(base_path, "**/*")
      end

    all =
      pattern
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.reject(fn path ->
        # Exclude VCS directories
        Enum.any?(@vcs_dirs, fn dir ->
          String.contains?(path, "/#{dir}/") or String.ends_with?(path, "/#{dir}")
        end)
      end)

    if file_type do
      ext = file_type_to_extension(file_type)
      Enum.filter(all, fn path -> String.ends_with?(path, ext) end)
    else
      all
    end
  end

  # Minimal type-to-extension map covering the most common rg types.
  defp file_type_to_extension(type) do
    Map.get(
      %{
        "go" => ".go",
        "py" => ".py",
        "js" => ".js",
        "ts" => ".ts",
        "rust" => ".rs",
        "java" => ".java",
        "rb" => ".rb",
        "ex" => ".ex",
        "exs" => ".exs",
        "c" => ".c",
        "cpp" => ".cpp",
        "cs" => ".cs",
        "sh" => ".sh",
        "yaml" => ".yaml",
        "json" => ".json",
        "html" => ".html",
        "css" => ".css"
      },
      type,
      ".#{type}"
    )
  end

  defp sort_by_mtime(paths) do
    paths
    |> Enum.map(fn path ->
      mtime =
        case File.stat(path, time: :posix) do
          {:ok, %File.Stat{mtime: t}} -> t
          _ -> 0
        end

      {path, mtime}
    end)
    |> Enum.sort_by(fn {_, t} -> t end, :desc)
    |> Enum.map(fn {path, _} -> path end)
  end

  # ── Head-limit / pagination ───────────────────────────────────────────────────

  # Returns `{sliced_items, applied_limit_or_nil}`.
  # `applied_limit` is non-nil only when truncation actually occurred, so the
  # model knows there may be more results to page through.
  defp apply_head_limit(items, limit, offset) do
    # Explicit 0 = unlimited
    if limit == 0 do
      {Enum.drop(items, offset), nil}
    else
      effective = limit || @default_head_limit
      after_offset = Enum.drop(items, offset)
      sliced = Enum.take(after_offset, effective)
      was_truncated = length(after_offset) > effective
      {sliced, if(was_truncated, do: effective, else: nil)}
    end
  end

  # ── Utilities ─────────────────────────────────────────────────────────────────

  defp resolve_search_path(params, context) do
    explicit = Map.get(params, "path") || Map.get(params, :path)

    if is_binary(explicit) and explicit != "" do
      Path.expand(explicit)
    else
      Map.get(context, :working_directory, File.cwd!())
    end
  end

  defp relativize(path, base_path) do
    base = String.trim_trailing(base_path, "/") <> "/"

    if String.starts_with?(path, base) do
      String.trim_leading(path, base)
    else
      path
    end
  end

  defp parse_integer(nil), do: nil
  defp parse_integer(v) when is_integer(v), do: v

  defp parse_integer(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_integer(_), do: nil

  defp truthy?(v) when is_boolean(v), do: v
  defp truthy?("true"), do: true
  defp truthy?(1), do: true
  defp truthy?(_), do: false
end
