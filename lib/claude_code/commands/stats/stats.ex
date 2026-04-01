defmodule ClaudeCode.Commands.Stats do
  @moduledoc """
  `/stats` — show Claude Code usage statistics and activity.

  Ported from:
    src/commands/stats/index.ts
    src/commands/stats/stats.tsx

  ## Behaviour

  The TS source renders a `<Stats>` React component that displays an
  interactive statistics dashboard with:

  * Total sessions, messages, active days
  * Current and longest usage streaks
  * Activity heatmap (daily message counts)
  * Per-model token usage and estimated cost
  * Peak activity day / hour

  In this Elixir port `call/1` returns the full statistics struct from
  `ClaudeCode.Utils.Stats` so the CLI layer can format it for display.

  Optional date filters can be passed via keyword opts:
    * `:from_date` — ISO 8601 date string `"YYYY-MM-DD"`
    * `:to_date`   — ISO 8601 date string

  ## Related modules

  * `ClaudeCode.Utils.Stats` — reads and aggregates JSONL session files
  """

  alias ClaudeCode.Utils.Stats

  @name "stats"
  @description "Show your Claude Code usage statistics and activity"
  @type_tag :local_jsx

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the stats command.

  Options:
    * `:from_date` — `"YYYY-MM-DD"` — only include data from this date
    * `:to_date`   — `"YYYY-MM-DD"` — only include data up to this date

  Returns `{:ok, Stats.claude_code_stats()}` or `{:error, String.t()}`.
  """
  @spec call(keyword()) ::
          {:ok, Stats.claude_code_stats()} | {:error, String.t()}
  def call(opts \\ []) do
    from_date = Keyword.get(opts, :from_date)
    to_date = Keyword.get(opts, :to_date)

    query_opts =
      []
      |> then(fn o -> if from_date, do: [{:from_date, from_date} | o], else: o end)
      |> then(fn o -> if to_date, do: [{:to_date, to_date} | o], else: o end)

    case Stats.get_stats(query_opts) do
      {:ok, stats} ->
        {:ok, stats}

      {:error, reason} ->
        {:error, "Failed to load statistics: #{inspect(reason)}"}
    end
  end

  @doc """
  Format the statistics as a plain-text summary.

  Useful for non-interactive output (pipes, CI, etc.).
  """
  @spec format_text(Stats.claude_code_stats()) :: String.t()
  def format_text(%{} = stats) do
    cost_usd = Stats.estimate_cost(stats.model_usage)

    streak_line =
      "Current streak: #{stats.streaks.current_streak} day(s) · " <>
        "Longest: #{stats.streaks.longest_streak} day(s)"

    model_lines =
      stats.model_usage
      |> Enum.map(fn {model, usage} ->
        total_tokens = usage.input_tokens + usage.output_tokens
        "  #{model}: #{format_integer(total_tokens)} tokens"
      end)
      |> Enum.join("\n")

    lines = [
      "Claude Code Usage Statistics",
      "─────────────────────────────",
      "Total sessions:  #{format_integer(stats.total_sessions)}",
      "Total messages:  #{format_integer(stats.total_messages)}",
      "Active days:     #{format_integer(stats.active_days)}",
      streak_line,
      "",
      "Estimated cost:  $#{Float.round(cost_usd, 4)}",
      "",
      "Token usage by model:",
      if(model_lines == "", do: "  (none)", else: model_lines),
      "",
      "First session:   #{stats.first_session_date || "—"}",
      "Last session:    #{stats.last_session_date || "—"}"
    ]

    Enum.join(lines, "\n")
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  @spec format_integer(non_neg_integer()) :: String.t()
  defp format_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
