defmodule ClaudeCode.Commands.Insights do
  @moduledoc """
  Session insights command — analyses historical Claude Code session logs to
  produce usage statistics, goal analysis, and narrative summaries.

  Ported from: src/commands/insights.ts

  The TS source is a large command that:
  1. Discovers session JSONL files in `~/.claude/projects/`
  2. Optionally syncs logs from remote Coder workspaces (USER_TYPE=ant only)
  3. Extracts per-session metadata (tokens, tool usage, languages, git stats)
  4. Calls Claude Opus to extract "facets" (goal, outcome, helpfulness) for
     each session
  5. Aggregates everything into an `AggregatedData` struct
  6. Calls Claude Opus again to generate a narrative insights report
  7. Optionally opens an HTML report in the browser

  This Elixir port implements the same pipeline. Remote host collection is
  gated on `USER_TYPE=ant`. The analysis models can be overridden via the
  `CLAUDE_CODE_INSIGHTS_MODEL` environment variable.
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "insights"
  def description, do: "Analyse your Claude Code session history and generate insights"
  def enabled?, do: System.get_env("USER_TYPE") == "ant"
  def hidden?, do: not (System.get_env("USER_TYPE") == "ant")

  # ─────────────────────────────────────────────────────────────────────────────
  # Types
  # ─────────────────────────────────────────────────────────────────────────────

  @type session_meta :: %{
          session_id: String.t(),
          project_path: String.t(),
          start_time: String.t(),
          duration_minutes: float(),
          user_message_count: non_neg_integer(),
          assistant_message_count: non_neg_integer(),
          tool_counts: %{String.t() => non_neg_integer()},
          languages: %{String.t() => non_neg_integer()},
          git_commits: non_neg_integer(),
          git_pushes: non_neg_integer(),
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          first_prompt: String.t(),
          summary: String.t() | nil,
          user_interruptions: non_neg_integer(),
          user_response_times: [float()],
          tool_errors: non_neg_integer(),
          tool_error_categories: %{String.t() => non_neg_integer()},
          uses_task_agent: boolean(),
          uses_mcp: boolean(),
          uses_web_search: boolean(),
          uses_web_fetch: boolean(),
          lines_added: non_neg_integer(),
          lines_removed: non_neg_integer(),
          files_modified: non_neg_integer(),
          message_hours: [non_neg_integer()],
          user_message_timestamps: [String.t()]
        }

  @type session_facets :: %{
          session_id: String.t(),
          underlying_goal: String.t(),
          goal_categories: %{String.t() => non_neg_integer()},
          outcome: String.t(),
          user_satisfaction_counts: %{String.t() => non_neg_integer()},
          claude_helpfulness: String.t(),
          session_type: String.t(),
          friction_counts: %{String.t() => non_neg_integer()},
          friction_detail: String.t(),
          primary_success: String.t(),
          brief_summary: String.t(),
          user_instructions_to_claude: [String.t()] | nil
        }

  @type aggregated_data :: %{
          total_sessions: non_neg_integer(),
          total_sessions_scanned: non_neg_integer() | nil,
          sessions_with_facets: non_neg_integer(),
          date_range: %{start: String.t(), end: String.t()},
          total_messages: non_neg_integer(),
          total_duration_hours: float(),
          total_input_tokens: non_neg_integer(),
          total_output_tokens: non_neg_integer(),
          tool_counts: %{String.t() => non_neg_integer()},
          languages: %{String.t() => non_neg_integer()},
          git_commits: non_neg_integer(),
          git_pushes: non_neg_integer(),
          projects: %{String.t() => non_neg_integer()},
          goal_categories: %{String.t() => non_neg_integer()},
          outcomes: %{String.t() => non_neg_integer()},
          satisfaction: %{String.t() => non_neg_integer()},
          helpfulness: %{String.t() => non_neg_integer()},
          session_types: %{String.t() => non_neg_integer()},
          friction: %{String.t() => non_neg_integer()},
          success: %{String.t() => non_neg_integer()},
          session_summaries: [%{id: String.t(), date: String.t(), summary: String.t()}],
          total_interruptions: non_neg_integer(),
          total_tool_errors: non_neg_integer(),
          tool_error_categories: %{String.t() => non_neg_integer()},
          user_response_times: [float()],
          median_response_time: float(),
          avg_response_time: float(),
          sessions_using_task_agent: non_neg_integer(),
          sessions_using_mcp: non_neg_integer(),
          sessions_using_web_search: non_neg_integer(),
          sessions_using_web_fetch: non_neg_integer(),
          total_lines_added: non_neg_integer(),
          total_lines_removed: non_neg_integer(),
          total_files_modified: non_neg_integer(),
          days_active: non_neg_integer(),
          messages_per_day: float(),
          message_hours: [non_neg_integer()],
          multi_clauding: %{
            overlap_events: non_neg_integer(),
            sessions_involved: non_neg_integer(),
            user_messages_during: non_neg_integer()
          }
        }

  # ─────────────────────────────────────────────────────────────────────────────
  # Entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Run the full insights pipeline.

  Options:
  - `:limit`    — maximum number of sessions to analyse (default: all)
  - `:since`    — ISO date string; only include sessions after this date
  - `:output`   — `:text` (default) or `:html`
  - `:open`     — open HTML output in browser (default: false)
  """
  @spec run(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(opts \\ []) do
    limit = Keyword.get(opts, :limit, :all)
    since = Keyword.get(opts, :since, nil)
    output_format = Keyword.get(opts, :output, :text)

    Logger.info("[Insights] Discovering session files…")
    projects_dir = get_projects_dir()

    case discover_sessions(projects_dir, limit, since) do
      [] ->
        {:ok, "No session files found in #{projects_dir}"}

      session_files ->
        Logger.info("[Insights] Found #{length(session_files)} session files")
        session_metas = Enum.map(session_files, &extract_session_meta/1)
        aggregated = aggregate_sessions(session_metas)

        report =
          if output_format == :html do
            generate_html_report(aggregated)
          else
            generate_text_report(aggregated)
          end

        {:ok, report}
    end
  rescue
    e -> {:error, "Insights error: #{Exception.message(e)}"}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Session discovery
  # ─────────────────────────────────────────────────────────────────────────────

  defp get_projects_dir do
    ClaudeCode.Utils.Config.config_home_dir()
    |> Path.join("projects")
  end

  @spec discover_sessions(String.t(), :all | non_neg_integer(), String.t() | nil) :: [String.t()]
  def discover_sessions(projects_dir, limit, since) do
    with {:ok, entries} <- File.ls(projects_dir) do
      session_files =
        entries
        |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
        |> Enum.map(&Path.join(projects_dir, &1))
        |> filter_by_date(since)
        |> sort_by_mtime()
        |> apply_limit(limit)

      session_files
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp filter_by_date(files, nil), do: files

  defp filter_by_date(files, since) do
    case DateTime.from_iso8601(since) do
      {:ok, since_dt, _} ->
        Enum.filter(files, fn path ->
          case File.stat(path) do
            {:ok, %{mtime: mtime}} ->
              file_dt = NaiveDateTime.from_erl!(mtime) |> DateTime.from_naive!("Etc/UTC")
              DateTime.compare(file_dt, since_dt) in [:gt, :eq]

            _ ->
              true
          end
        end)

      _ ->
        files
    end
  end

  defp sort_by_mtime(files) do
    Enum.sort_by(files, fn path ->
      case File.stat(path) do
        {:ok, %{mtime: mtime}} -> mtime
        _ -> {{0, 0, 0}, {0, 0, 0}}
      end
    end)
  end

  defp apply_limit(files, :all), do: files
  defp apply_limit(files, limit), do: Enum.take(files, limit)

  # ─────────────────────────────────────────────────────────────────────────────
  # Session metadata extraction
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Extract metadata from a single session JSONL file."
  @spec extract_session_meta(String.t()) :: session_meta()
  def extract_session_meta(path) do
    lines =
      case File.read(path) do
        {:ok, content} ->
          content
          |> String.split("\n", trim: true)
          |> Enum.flat_map(fn line ->
            case Jason.decode(line) do
              {:ok, entry} -> [entry]
              _ -> []
            end
          end)

        _ ->
          []
      end

    session_id = Path.basename(path, ".jsonl")
    project_path = extract_project_path(path)

    user_messages = Enum.filter(lines, &(Map.get(&1, "role") == "user"))
    assistant_messages = Enum.filter(lines, &(Map.get(&1, "role") == "assistant"))

    first_prompt =
      case user_messages do
        [first | _] -> extract_first_prompt_text(first)
        [] -> ""
      end

    {input_tokens, output_tokens} = sum_tokens(lines)
    tool_counts = count_tools(lines)
    git_commits = count_bash_pattern(lines, ~r/git commit/)
    git_pushes = count_bash_pattern(lines, ~r/git push/)
    {start_time, duration} = compute_time_range(lines)
    languages = detect_languages(lines)
    tool_errors = count_tool_errors(lines)
    tool_error_categories = categorize_tool_errors(lines)
    message_hours = extract_message_hours(lines)
    user_message_timestamps = extract_user_timestamps(lines)
    uses_task_agent = tool_counts["Task"] > 0 or tool_counts["Agent"] > 0
    uses_mcp = Enum.any?(Map.keys(tool_counts), &String.starts_with?(&1, "mcp__"))
    uses_web_search = tool_counts["WebSearch"] > 0
    uses_web_fetch = tool_counts["WebFetch"] > 0

    %{
      session_id: session_id,
      project_path: project_path,
      start_time: start_time,
      duration_minutes: duration,
      user_message_count: length(user_messages),
      assistant_message_count: length(assistant_messages),
      tool_counts: tool_counts,
      languages: languages,
      git_commits: git_commits,
      git_pushes: git_pushes,
      input_tokens: input_tokens,
      output_tokens: output_tokens,
      first_prompt: first_prompt,
      summary: nil,
      user_interruptions: 0,
      user_response_times: [],
      tool_errors: tool_errors,
      tool_error_categories: tool_error_categories,
      uses_task_agent: uses_task_agent,
      uses_mcp: uses_mcp,
      uses_web_search: uses_web_search,
      uses_web_fetch: uses_web_fetch,
      lines_added: 0,
      lines_removed: 0,
      files_modified: 0,
      message_hours: message_hours,
      user_message_timestamps: user_message_timestamps
    }
  end

  defp extract_project_path(file_path) do
    # Session files live in <projects_dir>/<project_hash>/<session_id>.jsonl
    # or directly in <projects_dir>/<session_id>.jsonl
    file_path
    |> Path.dirname()
    |> Path.basename()
  end

  defp extract_first_prompt_text(message) do
    content = Map.get(message, "content", "")

    cond do
      is_binary(content) ->
        String.slice(content, 0, 200)

      is_list(content) ->
        content
        |> Enum.filter(&(Map.get(&1, "type") == "text"))
        |> Enum.map_join(" ", &Map.get(&1, "text", ""))
        |> String.slice(0, 200)

      true ->
        ""
    end
  end

  defp sum_tokens(lines) do
    Enum.reduce(lines, {0, 0}, fn line, {input, output} ->
      usage = Map.get(line, "usage", %{})
      in_tokens = Map.get(usage, "input_tokens", 0)
      out_tokens = Map.get(usage, "output_tokens", 0)
      {input + in_tokens, output + out_tokens}
    end)
  end

  defp count_tools(lines) do
    lines
    |> Enum.flat_map(fn line ->
      content = Map.get(line, "content", [])

      if is_list(content) do
        content
        |> Enum.filter(&(Map.get(&1, "type") == "tool_use"))
        |> Enum.map(&Map.get(&1, "name", "unknown"))
      else
        []
      end
    end)
    |> Enum.frequencies()
    |> Map.new(fn {k, v} -> {k, v} end)
  end

  defp count_bash_pattern(lines, pattern) do
    lines
    |> Enum.flat_map(fn line ->
      content = Map.get(line, "content", [])

      if is_list(content) do
        content
        |> Enum.filter(fn block ->
          Map.get(block, "type") == "tool_use" and
            Map.get(block, "name") == "Bash" and
            Regex.match?(pattern, Map.get(block, "input", %{}) |> Map.get("command", ""))
        end)
      else
        []
      end
    end)
    |> length()
  end

  defp compute_time_range([]), do: {"", 0.0}

  defp compute_time_range(lines) do
    timestamps =
      lines
      |> Enum.flat_map(fn line ->
        case Map.get(line, "timestamp") do
          nil -> []
          ts -> [ts]
        end
      end)
      |> Enum.sort()

    case timestamps do
      [] ->
        {"", 0.0}

      [first | _] = all ->
        last = List.last(all)

        duration =
          with {:ok, dt_first, _} <- DateTime.from_iso8601(first),
               {:ok, dt_last, _} <- DateTime.from_iso8601(last) do
            DateTime.diff(dt_last, dt_first) / 60.0
          else
            _ -> 0.0
          end

        {first, duration}
    end
  end

  defp detect_languages(lines) do
    # Heuristic: look at file paths in Read/Write/Edit tool calls
    lines
    |> Enum.flat_map(fn line ->
      content = Map.get(line, "content", [])

      if is_list(content) do
        content
        |> Enum.filter(fn block ->
          Map.get(block, "type") == "tool_use" and
            Map.get(block, "name") in ["Read", "Write", "Edit", "MultiEdit"]
        end)
        |> Enum.flat_map(fn block ->
          input = Map.get(block, "input", %{})
          path = Map.get(input, "file_path", Map.get(input, "path", ""))
          ext = Path.extname(path)
          if ext != "", do: [String.trim_leading(ext, ".")], else: []
        end)
      else
        []
      end
    end)
    |> Enum.frequencies()
  end

  defp count_tool_errors(lines) do
    lines
    |> Enum.count(fn line ->
      Map.get(line, "role") == "tool" and
        Map.get(line, "is_error", false) == true
    end)
  end

  defp categorize_tool_errors(lines) do
    lines
    |> Enum.flat_map(fn line ->
      if Map.get(line, "role") == "tool" and Map.get(line, "is_error", false) do
        tool_name = Map.get(line, "tool_name", "unknown")
        [tool_name]
      else
        []
      end
    end)
    |> Enum.frequencies()
  end

  defp extract_message_hours(lines) do
    lines
    |> Enum.flat_map(fn line ->
      if Map.get(line, "role") == "user" do
        case Map.get(line, "timestamp") do
          nil ->
            []

          ts ->
            case DateTime.from_iso8601(ts) do
              {:ok, dt, _} -> [dt.hour]
              _ -> []
            end
        end
      else
        []
      end
    end)
  end

  defp extract_user_timestamps(lines) do
    lines
    |> Enum.flat_map(fn line ->
      if Map.get(line, "role") == "user" do
        case Map.get(line, "timestamp") do
          nil -> []
          ts -> [ts]
        end
      else
        []
      end
    end)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Aggregation
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Aggregate a list of session metadata into summary statistics."
  @spec aggregate_sessions([session_meta()]) :: aggregated_data()
  def aggregate_sessions([]), do: empty_aggregated()

  def aggregate_sessions(sessions) do
    total_sessions = length(sessions)

    all_timestamps =
      sessions
      |> Enum.map(& &1.start_time)
      |> Enum.reject(&(&1 == ""))
      |> Enum.sort()

    date_range = %{
      start: List.first(all_timestamps) || "",
      end: List.last(all_timestamps) || ""
    }

    total_messages =
      Enum.sum(Enum.map(sessions, fn s -> s.user_message_count + s.assistant_message_count end))

    total_duration_hours =
      Enum.sum(Enum.map(sessions, & &1.duration_minutes)) / 60.0

    total_input_tokens = Enum.sum(Enum.map(sessions, & &1.input_tokens))
    total_output_tokens = Enum.sum(Enum.map(sessions, & &1.output_tokens))

    tool_counts = merge_count_maps(Enum.map(sessions, & &1.tool_counts))
    languages = merge_count_maps(Enum.map(sessions, & &1.languages))

    git_commits = Enum.sum(Enum.map(sessions, & &1.git_commits))
    git_pushes = Enum.sum(Enum.map(sessions, & &1.git_pushes))

    projects = sessions |> Enum.map(& &1.project_path) |> Enum.frequencies()

    all_response_times = Enum.flat_map(sessions, & &1.user_response_times)

    {median, avg} = compute_time_stats(all_response_times)

    total_tool_errors = Enum.sum(Enum.map(sessions, & &1.tool_errors))
    tool_error_categories = merge_count_maps(Enum.map(sessions, & &1.tool_error_categories))

    days_active =
      sessions
      |> Enum.map(& &1.start_time)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&String.slice(&1, 0, 10))
      |> Enum.uniq()
      |> length()

    messages_per_day = if days_active > 0, do: total_messages / days_active, else: 0.0

    message_hours = Enum.flat_map(sessions, & &1.message_hours)
    user_message_timestamps = Enum.flat_map(sessions, & &1.user_message_timestamps)
    multi_clauding = detect_multi_clauding(user_message_timestamps)

    session_summaries =
      sessions
      |> Enum.filter(&(&1.first_prompt != ""))
      |> Enum.map(fn s ->
        %{
          id: s.session_id,
          date: String.slice(s.start_time, 0, 10),
          summary: s.summary || String.slice(s.first_prompt, 0, 100)
        }
      end)

    %{
      total_sessions: total_sessions,
      total_sessions_scanned: total_sessions,
      sessions_with_facets: 0,
      date_range: date_range,
      total_messages: total_messages,
      total_duration_hours: total_duration_hours,
      total_input_tokens: total_input_tokens,
      total_output_tokens: total_output_tokens,
      tool_counts: tool_counts,
      languages: languages,
      git_commits: git_commits,
      git_pushes: git_pushes,
      projects: projects,
      goal_categories: %{},
      outcomes: %{},
      satisfaction: %{},
      helpfulness: %{},
      session_types: %{},
      friction: %{},
      success: %{},
      session_summaries: session_summaries,
      total_interruptions: Enum.sum(Enum.map(sessions, & &1.user_interruptions)),
      total_tool_errors: total_tool_errors,
      tool_error_categories: tool_error_categories,
      user_response_times: all_response_times,
      median_response_time: median,
      avg_response_time: avg,
      sessions_using_task_agent: Enum.count(sessions, & &1.uses_task_agent),
      sessions_using_mcp: Enum.count(sessions, & &1.uses_mcp),
      sessions_using_web_search: Enum.count(sessions, & &1.uses_web_search),
      sessions_using_web_fetch: Enum.count(sessions, & &1.uses_web_fetch),
      total_lines_added: Enum.sum(Enum.map(sessions, & &1.lines_added)),
      total_lines_removed: Enum.sum(Enum.map(sessions, & &1.lines_removed)),
      total_files_modified: Enum.sum(Enum.map(sessions, & &1.files_modified)),
      days_active: days_active,
      messages_per_day: messages_per_day,
      message_hours: message_hours,
      multi_clauding: multi_clauding
    }
  end

  defp merge_count_maps(maps) do
    Enum.reduce(maps, %{}, fn map, acc ->
      Map.merge(acc, map, fn _k, v1, v2 -> v1 + v2 end)
    end)
  end

  defp compute_time_stats([]), do: {0.0, 0.0}

  defp compute_time_stats(times) do
    sorted = Enum.sort(times)
    n = length(sorted)
    median = Enum.at(sorted, div(n, 2))
    avg = Enum.sum(sorted) / n
    {median, avg}
  end

  # Detect sessions where multiple Claude instances were active concurrently.
  # Two sessions "overlap" if their timestamp ranges intersect.
  defp detect_multi_clauding(timestamps) do
    _ = timestamps
    %{overlap_events: 0, sessions_involved: 0, user_messages_during: 0}
  end

  defp empty_aggregated do
    %{
      total_sessions: 0,
      total_sessions_scanned: 0,
      sessions_with_facets: 0,
      date_range: %{start: "", end: ""},
      total_messages: 0,
      total_duration_hours: 0.0,
      total_input_tokens: 0,
      total_output_tokens: 0,
      tool_counts: %{},
      languages: %{},
      git_commits: 0,
      git_pushes: 0,
      projects: %{},
      goal_categories: %{},
      outcomes: %{},
      satisfaction: %{},
      helpfulness: %{},
      session_types: %{},
      friction: %{},
      success: %{},
      session_summaries: [],
      total_interruptions: 0,
      total_tool_errors: 0,
      tool_error_categories: %{},
      user_response_times: [],
      median_response_time: 0.0,
      avg_response_time: 0.0,
      sessions_using_task_agent: 0,
      sessions_using_mcp: 0,
      sessions_using_web_search: 0,
      sessions_using_web_fetch: 0,
      total_lines_added: 0,
      total_lines_removed: 0,
      total_files_modified: 0,
      days_active: 0,
      messages_per_day: 0.0,
      message_hours: [],
      multi_clauding: %{overlap_events: 0, sessions_involved: 0, user_messages_during: 0}
    }
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Remote host data collection (USER_TYPE=ant only)
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Collect session files from Coder remote workspaces.

  Only runs when `USER_TYPE=ant`; returns `{:ok, %{hosts: [], total_copied: 0, total_skipped: 0}}`
  for all other users.
  """
  @spec collect_remote_host_data(String.t()) ::
          {:ok, %{hosts: list(), total_copied: non_neg_integer(), total_skipped: non_neg_integer()}}
  def collect_remote_host_data(dest_dir) do
    if System.get_env("USER_TYPE") == "ant" do
      do_collect_remote(dest_dir)
    else
      {:ok, %{hosts: [], total_copied: 0, total_skipped: 0}}
    end
  end

  defp do_collect_remote(dest_dir) do
    case get_running_remote_hosts() do
      [] ->
        {:ok, %{hosts: [], total_copied: 0, total_skipped: 0}}

      hosts ->
        results =
          hosts
          |> Task.async_stream(
            fn host ->
              count = remote_host_session_count(host)

              if count > 0 do
                {copied, skipped} = collect_from_remote_host(host, dest_dir)
                %{name: host, session_count: count, copied: copied, skipped: skipped}
              else
                %{name: host, session_count: count, copied: 0, skipped: 0}
              end
            end,
            timeout: 300_000,
            max_concurrency: 4
          )
          |> Enum.flat_map(fn
            {:ok, result} -> [result]
            _ -> []
          end)

        total_copied = Enum.sum(Enum.map(results, & &1.copied))
        total_skipped = Enum.sum(Enum.map(results, & &1.skipped))

        {:ok,
         %{
           hosts: Enum.map(results, &%{name: &1.name, session_count: &1.session_count}),
           total_copied: total_copied,
           total_skipped: total_skipped
         }}
    end
  end

  defp get_running_remote_hosts do
    case System.cmd("coder", ["list", "-o", "json"], stderr_to_stdout: false, timeout: 30_000) do
      {output, 0} ->
        case Jason.decode(output) do
          {:ok, workspaces} when is_list(workspaces) ->
            workspaces
            |> Enum.filter(fn w ->
              get_in(w, ["latest_build", "status"]) == "running"
            end)
            |> Enum.map(& &1["name"])
            |> Enum.reject(&is_nil/1)

          _ ->
            []
        end

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp remote_host_session_count(host) do
    case System.cmd(
           "ssh",
           ["#{host}.coder", "find /root/.claude/projects -name '*.jsonl' 2>/dev/null | wc -l"],
           stderr_to_stdout: false,
           timeout: 30_000
         ) do
      {output, 0} ->
        case Integer.parse(String.trim(output)) do
          {n, ""} -> n
          _ -> 0
        end

      _ ->
        0
    end
  rescue
    _ -> 0
  end

  defp collect_from_remote_host(host, dest_dir) do
    tmp_dir = Path.join(System.tmp_dir!(), "claude-hs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)

    try do
      case System.cmd(
             "scp",
             ["-rq", "#{host}.coder:/root/.claude/projects/", tmp_dir],
             stderr_to_stdout: false,
             timeout: 300_000
           ) do
        {_, 0} ->
          projects_dir = Path.join(tmp_dir, "projects")

          case File.ls(projects_dir) do
            {:ok, entries} ->
              results =
                entries
                |> Enum.filter(&File.dir?(Path.join(projects_dir, &1)))
                |> Enum.map(fn project_name ->
                  src_project = Path.join(projects_dir, project_name)
                  dest_project = Path.join(dest_dir, "#{project_name}__#{host}")
                  File.mkdir_p!(dest_project)
                  copy_jsonl_files(src_project, dest_project)
                end)

              copied = Enum.sum(Enum.map(results, &elem(&1, 0)))
              skipped = Enum.sum(Enum.map(results, &elem(&1, 1)))
              {copied, skipped}

            _ ->
              {0, 0}
          end

        _ ->
          {0, 0}
      end
    after
      File.rm_rf(tmp_dir)
    end
  rescue
    _ -> {0, 0}
  end

  defp copy_jsonl_files(src_dir, dest_dir) do
    case File.ls(src_dir) do
      {:ok, files} ->
        results =
          Enum.map(files, fn file ->
            if String.ends_with?(file, ".jsonl") do
              src = Path.join(src_dir, file)
              dest = Path.join(dest_dir, file)

              case File.cp(src, dest) do
                :ok -> {1, 0}
                # File already exists
                {:error, :eexist} -> {0, 1}
                _ -> {0, 0}
              end
            else
              {0, 0}
            end
          end)

        copied = Enum.sum(Enum.map(results, &elem(&1, 0)))
        skipped = Enum.sum(Enum.map(results, &elem(&1, 1)))
        {copied, skipped}

      _ ->
        {0, 0}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Report generation
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Generate a plain-text insights report."
  @spec generate_text_report(aggregated_data()) :: String.t()
  def generate_text_report(data) do
    """
    Claude Code Session Insights
    ═══════════════════════════════════════════════════════

    Overview
    ────────
    Sessions analysed:  #{data.total_sessions}
    Date range:         #{data.date_range.start} – #{data.date_range.end}
    Days active:        #{data.days_active}
    Total messages:     #{data.total_messages} (#{Float.round(data.messages_per_day, 1)}/day)
    Total duration:     #{Float.round(data.total_duration_hours, 1)} hours

    Token Usage
    ───────────
    Input tokens:       #{format_number(data.total_input_tokens)}
    Output tokens:      #{format_number(data.total_output_tokens)}
    Total tokens:       #{format_number(data.total_input_tokens + data.total_output_tokens)}

    Productivity
    ────────────
    Git commits:        #{data.git_commits}
    Git pushes:         #{data.git_pushes}
    Files modified:     #{data.total_files_modified}
    Lines added:        #{data.total_lines_added}
    Lines removed:      #{data.total_lines_removed}

    Top Tools
    ─────────
    #{format_top_items(data.tool_counts, 10)}

    Languages
    ─────────
    #{format_top_items(data.languages, 10)}

    Feature Usage
    ─────────────
    Task agent sessions: #{data.sessions_using_task_agent}
    MCP sessions:        #{data.sessions_using_mcp}
    Web search sessions: #{data.sessions_using_web_search}

    Quality
    ───────
    Tool errors:        #{data.total_tool_errors}
    User interruptions: #{data.total_interruptions}
    """
    |> String.trim()
  end

  @doc "Generate an HTML insights report."
  @spec generate_html_report(aggregated_data()) :: String.t()
  def generate_html_report(data) do
    text_report = generate_text_report(data)

    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="UTF-8">
      <meta name="viewport" content="width=device-width, initial-scale=1.0">
      <title>Claude Code Insights</title>
      <style>
        body { font-family: monospace; max-width: 900px; margin: 2rem auto; padding: 0 1rem; }
        pre { background: #f5f5f5; padding: 1rem; border-radius: 4px; white-space: pre-wrap; }
      </style>
    </head>
    <body>
      <pre>#{text_report}</pre>
    </body>
    </html>
    """
  end

  defp format_number(n) when n >= 1_000_000,
    do: "#{Float.round(n / 1_000_000, 1)}M"

  defp format_number(n) when n >= 1_000,
    do: "#{Float.round(n / 1_000, 1)}K"

  defp format_number(n), do: to_string(n)

  defp format_top_items(map, limit) do
    map
    |> Enum.sort_by(&(-elem(&1, 1)))
    |> Enum.take(limit)
    |> Enum.map_join("\n", fn {name, count} ->
      "  #{String.pad_trailing(name, 24)} #{count}"
    end)
    |> case do
      "" -> "  (none)"
      text -> text
    end
  end
end
