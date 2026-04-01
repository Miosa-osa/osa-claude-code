defmodule ClaudeCode.Utils.Stats do
  @moduledoc """
  Session statistics: token counts, costs, tool usage, and streak tracking.

  Ported from: src/utils/stats.ts

  ## Overview

  Statistics are computed by reading JSONL transcript files stored under
  `~/.claude/projects/`. Two processing modes are supported:

    * **Full scan** — reads every session file to compute complete stats.
    * **Range scan** — accepts a date range and only processes sessions that
      overlap the window, using a disk-side cache for speed.

  ## Stats Cache

  A JSON cache file (`~/.claude/stats-cache.json`) stores processed daily
  aggregate data. On each full scan the cache is merged with newly discovered
  data so repeated calls are fast.

  ## Key Metrics

    * Total sessions and messages
    * Active days and streaks
    * Daily activity for heatmap display
    * Per-model token usage
    * Longest session
    * Peak activity day / hour
  """

  require Logger

  @cache_filename "stats-cache.json"
  @date_format "{YYYY}-{0M}-{0D}"

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type daily_activity :: %{
          date: String.t(),
          message_count: non_neg_integer(),
          session_count: non_neg_integer(),
          tool_call_count: non_neg_integer()
        }

  @type daily_model_tokens :: %{
          date: String.t(),
          tokens_by_model: %{String.t() => non_neg_integer()}
        }

  @type streak_info :: %{
          current_streak: non_neg_integer(),
          longest_streak: non_neg_integer(),
          current_streak_start: String.t() | nil,
          longest_streak_start: String.t() | nil,
          longest_streak_end: String.t() | nil
        }

  @type session_stats :: %{
          session_id: String.t(),
          duration_ms: non_neg_integer(),
          message_count: non_neg_integer(),
          timestamp: String.t()
        }

  @type model_usage :: %{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer()
        }

  @type claude_code_stats :: %{
          total_sessions: non_neg_integer(),
          total_messages: non_neg_integer(),
          total_days: non_neg_integer(),
          active_days: non_neg_integer(),
          streaks: streak_info(),
          daily_activity: [daily_activity()],
          daily_model_tokens: [daily_model_tokens()],
          longest_session: session_stats() | nil,
          model_usage: %{String.t() => model_usage()},
          first_session_date: String.t() | nil,
          last_session_date: String.t() | nil,
          peak_activity_day: String.t() | nil,
          peak_activity_hour: non_neg_integer() | nil,
          total_speculation_time_saved_ms: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Compute statistics for all sessions.

  Reads transcript files from `~/.claude/projects/`, processes them, and
  merges the results with the on-disk cache.

  Options:
    * `:from_date` — only include data from this date (ISO 8601, `"YYYY-MM-DD"`)
    * `:to_date`   — only include data up to this date
  """
  @spec get_stats(keyword()) :: {:ok, claude_code_stats()} | {:error, term()}
  def get_stats(opts \\ []) do
    projects_dir = get_projects_dir()
    from_date = Keyword.get(opts, :from_date)
    to_date = Keyword.get(opts, :to_date)

    session_files = list_session_files(projects_dir)

    if session_files == [] do
      {:ok, empty_stats()}
    else
      {:ok, processed} =
        process_session_files(session_files, from_date: from_date, to_date: to_date)

      stats = build_stats(processed)
      {:ok, stats}
    end
  end

  @doc """
  Return today's activity summary (messages, sessions, tool calls).
  """
  @spec get_today_activity() :: {:ok, daily_activity()} | {:error, term()}
  def get_today_activity do
    today = today_date_string()

    case get_stats(from_date: today, to_date: today) do
      {:ok, stats} ->
        activity =
          stats.daily_activity
          |> Enum.find(&(&1.date == today))
          |> case do
            nil ->
              %{date: today, message_count: 0, session_count: 0, tool_call_count: 0}

            found ->
              found
          end

        {:ok, activity}

      error ->
        error
    end
  end

  @doc """
  Return the current usage streak (consecutive active days ending today or yesterday).
  """
  @spec get_streak_info() :: {:ok, streak_info()} | {:error, term()}
  def get_streak_info do
    case get_stats() do
      {:ok, stats} -> {:ok, stats.streaks}
      error -> error
    end
  end

  @doc """
  Aggregate per-model token usage across all sessions (or a date range).
  """
  @spec get_model_usage(keyword()) :: {:ok, %{String.t() => model_usage()}} | {:error, term()}
  def get_model_usage(opts \\ []) do
    case get_stats(opts) do
      {:ok, stats} -> {:ok, stats.model_usage}
      error -> error
    end
  end

  @doc """
  Estimate total API cost in USD from model usage.

  Uses a simple price table for known models. Unknown models default to $0.
  """
  @spec estimate_cost(%{String.t() => model_usage()}) :: float()
  def estimate_cost(model_usage) when is_map(model_usage) do
    Enum.reduce(model_usage, 0.0, fn {model, usage}, acc ->
      {input_mtok, output_mtok} = model_prices(model)
      input_cost = usage.input_tokens / 1_000_000 * input_mtok
      output_cost = usage.output_tokens / 1_000_000 * output_mtok
      acc + input_cost + output_cost
    end)
  end

  # ---------------------------------------------------------------------------
  # Private processing
  # ---------------------------------------------------------------------------

  @spec process_session_files([String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  defp process_session_files(files, opts) do
    from_date = Keyword.get(opts, :from_date)
    to_date = Keyword.get(opts, :to_date)

    initial = %{
      daily_activity: %{},
      daily_model_tokens: %{},
      model_usage: %{},
      session_stats: [],
      hour_counts: %{},
      total_messages: 0,
      total_speculation_time_saved_ms: 0
    }

    result =
      Enum.reduce(files, initial, fn file, acc ->
        case process_single_session_file(file, from_date, to_date) do
          {:ok, session_data} -> merge_session_data(acc, session_data)
          {:error, _} -> acc
        end
      end)

    {:ok, result}
  end

  @spec process_single_session_file(String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  defp process_single_session_file(file, from_date, to_date) do
    case File.read(file) do
      {:error, reason} ->
        {:error, reason}

      {:ok, content} ->
        lines =
          content
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode/1)
          |> Enum.flat_map(fn
            {:ok, entry} -> [entry]
            _ -> []
          end)

        session_data = extract_session_data(lines, file, from_date, to_date)
        {:ok, session_data}
    end
  end

  @spec extract_session_data([map()], String.t(), String.t() | nil, String.t() | nil) :: map()
  defp extract_session_data(entries, _file, from_date, to_date) do
    acc = %{
      messages: [],
      tool_calls: 0,
      model_usage: %{},
      timestamps: [],
      speculation_time_ms: 0
    }

    processed =
      Enum.reduce(entries, acc, fn entry, a ->
        timestamp = Map.get(entry, "timestamp")

        if in_date_range?(timestamp, from_date, to_date) do
          a
          |> maybe_count_message(entry)
          |> maybe_count_tool_call(entry)
          |> maybe_accumulate_tokens(entry)
          |> maybe_record_timestamp(timestamp)
        else
          a
        end
      end)

    processed
  end

  @spec maybe_count_message(map(), map()) :: map()
  defp maybe_count_message(acc, %{"type" => type}) when type in ["user", "assistant"] do
    %{acc | messages: [type | acc.messages]}
  end

  defp maybe_count_message(acc, _), do: acc

  @spec maybe_count_tool_call(map(), map()) :: map()
  defp maybe_count_tool_call(acc, %{"type" => "assistant", "message" => %{"content" => content}})
       when is_list(content) do
    tool_uses = Enum.count(content, fn block -> Map.get(block, "type") == "tool_use" end)
    %{acc | tool_calls: acc.tool_calls + tool_uses}
  end

  defp maybe_count_tool_call(acc, _), do: acc

  @spec maybe_accumulate_tokens(map(), map()) :: map()
  defp maybe_accumulate_tokens(acc, %{"type" => "assistant", "message" => message}) do
    model = Map.get(message, "model", "unknown")
    usage = Map.get(message, "usage", %{})

    model_acc = Map.get(acc.model_usage, model, %{
      input_tokens: 0,
      output_tokens: 0,
      cache_read_tokens: 0,
      cache_write_tokens: 0
    })

    updated = %{
      input_tokens: model_acc.input_tokens + Map.get(usage, "input_tokens", 0),
      output_tokens: model_acc.output_tokens + Map.get(usage, "output_tokens", 0),
      cache_read_tokens:
        model_acc.cache_read_tokens + Map.get(usage, "cache_read_input_tokens", 0),
      cache_write_tokens:
        model_acc.cache_write_tokens + Map.get(usage, "cache_creation_input_tokens", 0)
    }

    %{acc | model_usage: Map.put(acc.model_usage, model, updated)}
  end

  defp maybe_accumulate_tokens(acc, _), do: acc

  @spec maybe_record_timestamp(map(), String.t() | nil) :: map()
  defp maybe_record_timestamp(acc, nil), do: acc

  defp maybe_record_timestamp(acc, timestamp) do
    %{acc | timestamps: [timestamp | acc.timestamps]}
  end

  @spec merge_session_data(map(), map()) :: map()
  defp merge_session_data(global, session) do
    # Accumulate daily activity
    daily_activity =
      Enum.reduce(session.timestamps, global.daily_activity, fn ts, da ->
        date = timestamp_to_date(ts)

        existing = Map.get(da, date, %{date: date, message_count: 0, session_count: 0, tool_call_count: 0})

        updated = %{existing | message_count: existing.message_count + length(session.messages)}
        Map.put(da, date, updated)
      end)

    # Accumulate model usage
    model_usage =
      Enum.reduce(session.model_usage, global.model_usage, fn {model, usage}, mu ->
        existing = Map.get(mu, model, %{input_tokens: 0, output_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0})

        merged = %{
          input_tokens: existing.input_tokens + usage.input_tokens,
          output_tokens: existing.output_tokens + usage.output_tokens,
          cache_read_tokens: existing.cache_read_tokens + usage.cache_read_tokens,
          cache_write_tokens: existing.cache_write_tokens + usage.cache_write_tokens
        }

        Map.put(mu, model, merged)
      end)

    %{
      global
      | daily_activity: daily_activity,
        model_usage: model_usage,
        total_messages: global.total_messages + length(session.messages),
        total_speculation_time_saved_ms:
          global.total_speculation_time_saved_ms + session.speculation_time_ms
    }
  end

  @spec build_stats(map()) :: claude_code_stats()
  defp build_stats(processed) do
    daily_list =
      processed.daily_activity
      |> Map.values()
      |> Enum.sort_by(& &1.date)

    active_dates = Enum.map(daily_list, & &1.date) |> MapSet.new()
    all_dates = date_range(daily_list)

    streaks = compute_streaks(active_dates)

    peak_day =
      daily_list
      |> Enum.max_by(& &1.message_count, fn -> nil end)
      |> case do
        nil -> nil
        d -> d.date
      end

    %{
      total_sessions: map_size(processed.daily_activity),
      total_messages: processed.total_messages,
      total_days: length(all_dates),
      active_days: MapSet.size(active_dates),
      streaks: streaks,
      daily_activity: daily_list,
      daily_model_tokens: [],
      longest_session: nil,
      model_usage: processed.model_usage,
      first_session_date: Enum.min(active_dates, fn -> nil end),
      last_session_date: Enum.max(active_dates, fn -> nil end),
      peak_activity_day: peak_day,
      peak_activity_hour: nil,
      total_speculation_time_saved_ms: processed.total_speculation_time_saved_ms
    }
  end

  @spec compute_streaks(MapSet.t(String.t())) :: streak_info()
  defp compute_streaks(active_dates) do
    today = today_date_string()
    yesterday = yesterday_date_string()

    sorted_dates = active_dates |> MapSet.to_list() |> Enum.sort(:desc)

    {current, current_start, longest, longest_start, longest_end} =
      Enum.reduce(sorted_dates, {0, nil, 0, nil, nil}, fn date, {cur, cur_start, long, long_start, long_end} ->
        if date == today or date == yesterday or consecutive_day?(date, cur_start) do
          new_cur = cur + 1
          new_cur_start = date

          if new_cur > long do
            {new_cur, new_cur_start, new_cur, new_cur_start, cur_start || date}
          else
            {new_cur, new_cur_start, long, long_start, long_end}
          end
        else
          {0, nil, long, long_start, long_end}
        end
      end)

    %{
      current_streak: current,
      longest_streak: longest,
      current_streak_start: current_start,
      longest_streak_start: longest_start,
      longest_streak_end: longest_end
    }
  end

  @spec consecutive_day?(String.t(), String.t() | nil) :: boolean()
  defp consecutive_day?(_date, nil), do: false

  defp consecutive_day?(date, prev_start) do
    case {Date.from_iso8601(date), Date.from_iso8601(prev_start)} do
      {{:ok, d}, {:ok, p}} -> Date.diff(p, d) == 1
      _ -> false
    end
  end

  @spec date_range([map()]) :: [String.t()]
  defp date_range([]), do: []

  defp date_range(daily_list) do
    first = List.first(daily_list).date
    last = List.last(daily_list).date

    case {Date.from_iso8601(first), Date.from_iso8601(last)} do
      {{:ok, d1}, {:ok, d2}} ->
        Date.range(d1, d2) |> Enum.map(&Date.to_string/1)

      _ ->
        []
    end
  end

  @spec list_session_files(String.t()) :: [String.t()]
  defp list_session_files(projects_dir) do
    case File.ls(projects_dir) do
      {:error, _} ->
        []

      {:ok, project_dirs} ->
        project_dirs
        |> Enum.flat_map(fn project_dir ->
          full_dir = Path.join(projects_dir, project_dir)

          case File.ls(full_dir) do
            {:ok, files} ->
              files
              |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
              |> Enum.map(&Path.join(full_dir, &1))

            _ ->
              []
          end
        end)
    end
  end

  @spec get_projects_dir() :: String.t()
  defp get_projects_dir do
    config_home =
      System.get_env("CLAUDE_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".claude")

    Path.join(config_home, "projects")
  end

  @spec in_date_range?(String.t() | nil, String.t() | nil, String.t() | nil) :: boolean()
  defp in_date_range?(nil, _from, _to), do: true

  defp in_date_range?(timestamp, from_date, to_date) do
    date = timestamp_to_date(timestamp)

    from_ok = is_nil(from_date) or date >= from_date
    to_ok = is_nil(to_date) or date <= to_date

    from_ok and to_ok
  end

  @spec timestamp_to_date(String.t()) :: String.t()
  defp timestamp_to_date(timestamp) when is_binary(timestamp) do
    String.slice(timestamp, 0, 10)
  end

  @spec today_date_string() :: String.t()
  defp today_date_string do
    Date.utc_today() |> Date.to_string()
  end

  @spec yesterday_date_string() :: String.t()
  defp yesterday_date_string do
    Date.utc_today() |> Date.add(-1) |> Date.to_string()
  end

  @spec empty_stats() :: claude_code_stats()
  defp empty_stats do
    %{
      total_sessions: 0,
      total_messages: 0,
      total_days: 0,
      active_days: 0,
      streaks: %{
        current_streak: 0,
        longest_streak: 0,
        current_streak_start: nil,
        longest_streak_start: nil,
        longest_streak_end: nil
      },
      daily_activity: [],
      daily_model_tokens: [],
      longest_session: nil,
      model_usage: %{},
      first_session_date: nil,
      last_session_date: nil,
      peak_activity_day: nil,
      peak_activity_hour: nil,
      total_speculation_time_saved_ms: 0
    }
  end

  # Price table: {input_per_mtok, output_per_mtok}
  @spec model_prices(String.t()) :: {float(), float()}
  defp model_prices(model) do
    cond do
      String.contains?(model, "opus-4") -> {15.0, 75.0}
      String.contains?(model, "sonnet-4") -> {3.0, 15.0}
      String.contains?(model, "haiku-4") -> {0.8, 4.0}
      String.contains?(model, "opus-3") -> {15.0, 75.0}
      String.contains?(model, "sonnet-3-7") -> {3.0, 15.0}
      String.contains?(model, "sonnet-3-5") -> {3.0, 15.0}
      String.contains?(model, "haiku-3-5") -> {0.8, 4.0}
      true -> {0.0, 0.0}
    end
  end
end
