defmodule ClaudeCode.Utils.Format do
  @moduledoc """
  Pure display formatters for human-readable strings.

  Ported from: src/utils/format.ts

  ## Overview

  All functions are side-effect free.  No Ink / terminal-width knowledge is
  required — width-aware truncation belongs to `ClaudeCode.Utils.Truncate`.

  ## Key Functions

    * `format_file_size/1` — Bytes → "1.5KB" / "2.3MB" / etc.
    * `format_duration/2` — Milliseconds → "3m 45s" / "2h 10m 30s" / etc.
    * `format_seconds_short/1` — Milliseconds → "1.2s" (always shows decimal).
    * `format_number/1` — Compact number → "1.3k" / "2.5m".
    * `format_tokens/1` — Like `format_number` but strips trailing `.0`.
    * `format_relative_time/2` — Date → "5m ago" / "in 3d".
    * `format_log_metadata/1` — Composite metadata string for session lists.
  """

  # ---------------------------------------------------------------------------
  # File size
  # ---------------------------------------------------------------------------

  @doc """
  Formats a byte count to a human-readable string.

  ## Examples

      iex> ClaudeCode.Utils.Format.format_file_size(1536)
      "1.5KB"

      iex> ClaudeCode.Utils.Format.format_file_size(512)
      "512 bytes"
  """
  @spec format_file_size(non_neg_integer()) :: String.t()
  def format_file_size(bytes) when is_integer(bytes) and bytes >= 0 do
    kb = bytes / 1024

    cond do
      kb < 1 ->
        "#{bytes} bytes"

      kb < 1024 ->
        format_unit(kb, "KB")

      true ->
        mb = kb / 1024

        if mb < 1024 do
          format_unit(mb, "MB")
        else
          format_unit(mb / 1024, "GB")
        end
    end
  end

  @spec format_unit(float(), String.t()) :: String.t()
  defp format_unit(value, unit) do
    formatted = :erlang.float_to_binary(value, decimals: 1)
    # Strip ".0" suffix like JS's replace(/\.0$/, '')
    formatted = if String.ends_with?(formatted, ".0"), do: String.slice(formatted, 0..-3//1), else: formatted
    "#{formatted}#{unit}"
  end

  # ---------------------------------------------------------------------------
  # Duration
  # ---------------------------------------------------------------------------

  @doc """
  Formats milliseconds as a human-readable duration string.

  ## Options

    * `:hide_trailing_zeros` — Omit zero-valued trailing units (default `false`).
    * `:most_significant_only` — Return only the largest unit (default `false`).

  ## Examples

      iex> ClaudeCode.Utils.Format.format_duration(3_750)
      "3s"

      iex> ClaudeCode.Utils.Format.format_duration(3_750_000)
      "1h 2m 30s"
  """
  @spec format_duration(number(), keyword()) :: String.t()
  def format_duration(ms, opts \\ [])

  def format_duration(0, _opts), do: "0s"

  def format_duration(ms, opts) when ms < 60_000 do
    if ms < 1 do
      s = Float.round(ms / 1000, 1) |> :erlang.float_to_binary(decimals: 1)
      "#{s}s"
    else
      "#{trunc(ms / 1000)}s"
    end
  end

  def format_duration(ms, opts) do
    hide = Keyword.get(opts, :hide_trailing_zeros, false)
    most_significant = Keyword.get(opts, :most_significant_only, false)

    total_s = round(ms / 1000)
    days = div(total_s, 86_400)
    hours = div(rem(total_s, 86_400), 3_600)
    minutes = div(rem(total_s, 3_600), 60)
    seconds = rem(total_s, 60)

    if most_significant do
      cond do
        days > 0 -> "#{days}d"
        hours > 0 -> "#{hours}h"
        minutes > 0 -> "#{minutes}m"
        true -> "#{seconds}s"
      end
    else
      format_parts(days, hours, minutes, seconds, hide)
    end
  end

  @spec format_parts(integer(), integer(), integer(), integer(), boolean()) :: String.t()
  defp format_parts(days, hours, minutes, seconds, hide) do
    cond do
      days > 0 ->
        cond do
          hide and hours == 0 and minutes == 0 -> "#{days}d"
          hide and minutes == 0 -> "#{days}d #{hours}h"
          true -> "#{days}d #{hours}h #{minutes}m"
        end

      hours > 0 ->
        cond do
          hide and minutes == 0 and seconds == 0 -> "#{hours}h"
          hide and seconds == 0 -> "#{hours}h #{minutes}m"
          true -> "#{hours}h #{minutes}m #{seconds}s"
        end

      minutes > 0 ->
        if hide and seconds == 0 do
          "#{minutes}m"
        else
          "#{minutes}m #{seconds}s"
        end

      true ->
        "#{seconds}s"
    end
  end

  @doc """
  Formats milliseconds as seconds with one decimal place.

  Always shows the decimal — use for sub-minute timings where the fractional
  second is meaningful.

  ## Examples

      iex> ClaudeCode.Utils.Format.format_seconds_short(1234)
      "1.2s"
  """
  @spec format_seconds_short(number()) :: String.t()
  def format_seconds_short(ms) do
    s = Float.round(ms / 1000, 1)
    "#{:erlang.float_to_binary(s, decimals: 1)}s"
  end

  # ---------------------------------------------------------------------------
  # Numbers
  # ---------------------------------------------------------------------------

  @doc """
  Formats a number using compact notation.

  Numbers >= 1000 use k/m/b suffixes with one decimal place.

  ## Examples

      iex> ClaudeCode.Utils.Format.format_number(1321)
      "1.3k"

      iex> ClaudeCode.Utils.Format.format_number(900)
      "900"
  """
  @spec format_number(number()) :: String.t()
  def format_number(n) when n >= 1_000_000_000 do
    "#{Float.round(n / 1_000_000_000, 1) |> one_decimal()}b"
  end

  def format_number(n) when n >= 1_000_000 do
    "#{Float.round(n / 1_000_000, 1) |> one_decimal()}m"
  end

  def format_number(n) when n >= 1_000 do
    "#{Float.round(n / 1_000, 1) |> one_decimal()}k"
  end

  def format_number(n), do: "#{round(n)}"

  @spec one_decimal(float()) :: String.t()
  defp one_decimal(f), do: :erlang.float_to_binary(f, decimals: 1)

  @doc """
  Like `format_number/1` but strips trailing `.0` (used for token counts).

  ## Examples

      iex> ClaudeCode.Utils.Format.format_tokens(1000)
      "1k"

      iex> ClaudeCode.Utils.Format.format_tokens(1300)
      "1.3k"
  """
  @spec format_tokens(number()) :: String.t()
  def format_tokens(n) do
    format_number(n) |> String.replace(".0", "")
  end

  # ---------------------------------------------------------------------------
  # Relative time
  # ---------------------------------------------------------------------------

  @intervals [
    {:year, 31_536_000, "y"},
    {:month, 2_592_000, "mo"},
    {:week, 604_800, "w"},
    {:day, 86_400, "d"},
    {:hour, 3_600, "h"},
    {:minute, 60, "m"},
    {:second, 1, "s"}
  ]

  @doc """
  Formats a `DateTime` relative to `now` (defaults to `DateTime.utc_now/0`).

  Returns strings like `"5m ago"`, `"in 3d"`, `"0s ago"`.

  ## Options

    * `:now` — Override the reference time (defaults to `DateTime.utc_now()`).
    * `:style` — `:narrow` (default) or `:long`.
  """
  @spec format_relative_time(DateTime.t(), keyword()) :: String.t()
  def format_relative_time(date, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    diff_ms = DateTime.diff(date, now, :millisecond)
    diff_s = trunc(diff_ms / 1000)
    style = Keyword.get(opts, :style, :narrow)

    abs_diff = abs(diff_s)

    result =
      Enum.find_value(@intervals, fn {_unit, seconds, short_unit} ->
        if abs_diff >= seconds do
          value = trunc(diff_s / seconds)
          abs_value = abs(value)

          if style == :narrow do
            if diff_s < 0 do
              "#{abs_value}#{short_unit} ago"
            else
              "in #{value}#{short_unit}"
            end
          else
            if diff_s < 0 do
              "#{abs_value} #{short_unit} ago"
            else
              "in #{value} #{short_unit}"
            end
          end
        end
      end)

    result ||
      if diff_s <= 0 do
        "0s ago"
      else
        "in 0s"
      end
  end

  @doc """
  Like `format_relative_time/2` but always describes the past as "X ago".

  For future dates the sign is removed and the raw "in X" format is used.
  """
  @spec format_relative_time_ago(DateTime.t(), keyword()) :: String.t()
  def format_relative_time_ago(date, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    format_relative_time(date, Keyword.put(opts, :now, now))
  end

  # ---------------------------------------------------------------------------
  # Log metadata
  # ---------------------------------------------------------------------------

  @doc """
  Formats composite metadata for a session list entry.

  `log` must contain at least `:modified` (a `DateTime`) and
  `:message_count` (an integer).  Optional keys: `:file_size`, `:git_branch`,
  `:tag`, `:agent_setting`, `:pr_number`, `:pr_repository`.

  ## Examples

      iex> ClaudeCode.Utils.Format.format_log_metadata(%{
      ...>   modified: DateTime.utc_now(),
      ...>   message_count: 42,
      ...>   git_branch: "main"
      ...> })
      "0s ago · main · 42 messages"
  """
  @spec format_log_metadata(map()) :: String.t()
  def format_log_metadata(log) do
    size_or_count =
      if log[:file_size] do
        format_file_size(log.file_size)
      else
        "#{log.message_count} messages"
      end

    parts =
      [format_relative_time_ago(log.modified, style: :short)] ++
        (if log[:git_branch], do: [log.git_branch], else: []) ++
        [size_or_count]

    parts = if log[:tag], do: parts ++ ["##{log.tag}"], else: parts
    parts = if log[:agent_setting], do: parts ++ ["@#{log.agent_setting}"], else: parts

    parts =
      if log[:pr_number] do
        label =
          if log[:pr_repository] do
            "#{log.pr_repository}##{log.pr_number}"
          else
            "##{log.pr_number}"
          end

        parts ++ [label]
      else
        parts
      end

    Enum.join(parts, " · ")
  end

  # ---------------------------------------------------------------------------
  # Reset time
  # ---------------------------------------------------------------------------

  @doc """
  Formats a POSIX timestamp (seconds) as a readable reset time string.

  Returns `nil` when `timestamp_seconds` is `nil` or 0.
  """
  @spec format_reset_time(integer() | nil, boolean(), boolean()) :: String.t() | nil
  def format_reset_time(timestamp_seconds, show_timezone \\ false, show_time \\ true)
  def format_reset_time(nil, _, _), do: nil
  def format_reset_time(0, _, _), do: nil

  def format_reset_time(ts_s, show_timezone, show_time) do
    dt = DateTime.from_unix!(ts_s)
    now = DateTime.utc_now()
    hours_until = DateTime.diff(dt, now, :second) / 3600

    time_str =
      if show_time do
        Calendar.strftime(dt, "%l:%M%P") |> String.trim()
      else
        Calendar.strftime(dt, "%b %-d")
      end

    tz_suffix = if show_timezone, do: " (UTC)", else: ""

    # Format date as well when reset > 24h away
    if hours_until > 24 do
      date_str = Calendar.strftime(dt, "%b %-d")

      if show_time do
        "#{date_str} #{time_str}#{tz_suffix}"
      else
        "#{date_str}#{tz_suffix}"
      end
    else
      "#{time_str}#{tz_suffix}"
    end
  end
end
