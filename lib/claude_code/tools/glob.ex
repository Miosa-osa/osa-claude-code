defmodule ClaudeCode.Tools.Glob do
  @moduledoc """
  Fast file pattern matching using glob expressions.

  Ported from: src/tools/GlobTool/GlobTool.ts

  Key behaviours:
  - Accepts standard glob patterns including `**`, `*.ex`, `src/**/*.ts`, etc.
  - Uses `Path.wildcard/2` which is backed by Erlang's `:filelib.wildcard/2`.
  - Results are sorted by modification time (most recently modified first),
    matching the TypeScript implementation's sort order.
  - An optional `path` parameter scopes the search to a specific directory;
    defaults to the session's current working directory.
  - Results are capped at `max_results` (default 100, configurable via context).
    When the cap is hit a truncation notice is appended.
  - Read-only and concurrency-safe: multiple glob calls may run in parallel.
  """

  use ClaudeCode.Tool

  @default_max_results 100

  # ── Required callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Glob"

  @impl ClaudeCode.Tool
  def description do
    """
    - Fast file pattern matching tool that works with any codebase size
    - Supports glob patterns like "**/*.js" or "src/**/*.ts"
    - Returns matching file paths sorted by modification time
    - Use this tool when you need to find files by name patterns
    - When you are doing an open ended search that may require multiple rounds of \
    globbing and grepping, use the Agent tool instead
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "pattern" => %{
          "type" => "string",
          "description" => "The glob pattern to match files against"
        },
        "path" => %{
          "type" => "string",
          "description" =>
            "The directory to search in. If not specified, the current working directory " <>
              "will be used. IMPORTANT: Omit this field to use the default directory. " <>
              "DO NOT enter \"undefined\" or \"null\" - simply omit it for the default behavior. " <>
              "Must be a valid directory path if provided."
        }
      },
      "required" => ["pattern"]
    }
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    pattern = Map.get(params, "pattern") || Map.get(params, :pattern, "")
    search_path = resolve_search_path(params, context)
    max_results = resolve_max_results(context)

    start_ms = System.monotonic_time(:millisecond)

    with :ok <- validate_search_path(search_path) do
      {files, truncated} = run_glob(pattern, search_path, max_results)
      duration_ms = System.monotonic_time(:millisecond) - start_ms

      result = %{
        filenames: files,
        num_files: length(files),
        duration_ms: duration_ms,
        truncated: truncated
      }

      {:ok, ClaudeCode.Tool.ok_result(result)}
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

      is_binary(search_path) and search_path != "" and not File.dir?(Path.expand(search_path)) ->
        {:error, "Directory does not exist: #{search_path}", 2}

      true ->
        :ok
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(params, context) do
    search_path =
      (Map.get(params, "path") || Map.get(params, :path, ""))
      |> Path.expand()

    permission_ctx = Map.get(context, :tool_permission_context, %{})
    denied_rules = Map.get(permission_ctx, :always_deny_rules, %{})
    denied_paths = extract_path_rules(denied_rules)

    if search_path != "" and
         Enum.any?(denied_paths, &String.starts_with?(search_path, &1)) do
      :deny
    else
      :allow
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "find files by name pattern or wildcard"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"pattern" => pattern}), do: pattern
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def get_path(%{"path" => path}) when is_binary(path) and path != "" do
    Path.expand(path)
  end

  def get_path(_params) do
    # Return cwd-ish sentinel; the real cwd is resolved per-call.
    nil
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp resolve_search_path(params, context) do
    explicit = Map.get(params, "path") || Map.get(params, :path)

    if is_binary(explicit) and explicit != "" do
      Path.expand(explicit)
    else
      Map.get(context, :working_directory, File.cwd!())
    end
  end

  defp resolve_max_results(context) do
    context
    |> Map.get(:glob_limits, %{})
    |> Map.get(:max_results, @default_max_results)
  end

  defp validate_search_path(path) do
    if File.dir?(path) do
      :ok
    else
      {:error, "Search path does not exist or is not a directory: #{path}"}
    end
  end

  defp run_glob(pattern, base_path, max_results) do
    # Build the absolute pattern by joining base_path and pattern.
    # If the pattern is already absolute, use it as-is.
    abs_pattern =
      if Path.type(pattern) == :absolute do
        pattern
      else
        Path.join(base_path, pattern)
      end

    matches =
      abs_pattern
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> sort_by_mtime()

    total = length(matches)
    truncated = total > max_results

    files =
      matches
      |> Enum.take(max_results)
      |> relativize_to(base_path)

    {files, truncated}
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
    |> Enum.sort_by(fn {_path, mtime} -> mtime end, :desc)
    |> Enum.map(fn {path, _mtime} -> path end)
  end

  defp relativize_to(paths, base_path) do
    base = String.trim_trailing(base_path, "/") <> "/"

    Enum.map(paths, fn path ->
      if String.starts_with?(path, base) do
        String.trim_leading(path, base)
      else
        path
      end
    end)
  end

  defp extract_path_rules(rules_by_source) do
    rules_by_source
    |> Map.values()
    |> List.flatten()
    |> Enum.flat_map(fn
      {_tool, path} when is_binary(path) -> [path]
      _ -> []
    end)
  end
end
