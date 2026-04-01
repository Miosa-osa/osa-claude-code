defmodule ClaudeCode.Memory.Age do
  @moduledoc """
  Memory aging and freshness utilities.

  Ported from: src/memdir/memoryAge.ts

  Provides human-readable age strings and staleness caveats for memory files.
  The model reasons about "47 days ago" more reliably than a raw ISO timestamp
  when deciding whether to trust a cached observation.
  """

  @milliseconds_per_day 86_400_000

  @doc """
  Days elapsed since the given mtime (Unix milliseconds).

  Floor-rounded — 0 for today, 1 for yesterday, 2+ for older.
  Negative inputs (future mtime, clock skew) are clamped to 0.
  """
  @spec memory_age_days(integer()) :: non_neg_integer()
  def memory_age_days(mtime_ms) do
    elapsed = System.system_time(:millisecond) - mtime_ms
    max(0, div(elapsed, @milliseconds_per_day))
  end

  @doc """
  Human-readable age string.

  Models are poor at date arithmetic — a raw ISO timestamp doesn't trigger
  staleness reasoning the way "47 days ago" does.
  """
  @spec memory_age(integer()) :: String.t()
  def memory_age(mtime_ms) do
    case memory_age_days(mtime_ms) do
      0 -> "today"
      1 -> "yesterday"
      d -> "#{d} days ago"
    end
  end

  @doc """
  Plain-text staleness caveat for memories more than 1 day old.

  Returns `""` for fresh (today/yesterday) memories — a warning there is
  noise.  Use this when the consumer already provides its own wrapping
  (e.g. the relevant_memories injector wraps in a system reminder).

  Motivated by user reports of stale code-state memories (file:line citations
  to code that has since changed) being asserted as fact — the citation makes
  the stale claim sound more authoritative, not less.
  """
  @spec memory_freshness_text(integer()) :: String.t()
  def memory_freshness_text(mtime_ms) do
    case memory_age_days(mtime_ms) do
      d when d <= 1 ->
        ""

      d ->
        "This memory is #{d} days old. " <>
          "Memories are point-in-time observations, not live state — " <>
          "claims about code behavior or file:line citations may be outdated. " <>
          "Verify against current code before asserting as fact."
    end
  end

  @doc """
  Per-memory staleness note wrapped in `<system-reminder>` tags.

  Returns `""` for memories 1 day old or less.  Use this for callers that
  don't add their own system-reminder wrapper (e.g. FileReadTool output).
  """
  @spec memory_freshness_note(integer()) :: String.t()
  def memory_freshness_note(mtime_ms) do
    case memory_freshness_text(mtime_ms) do
      "" -> ""
      text -> "<system-reminder>#{text}</system-reminder>\n"
    end
  end

  @doc """
  Returns true when a memory is considered stale (older than 1 day).
  """
  @spec stale?(integer()) :: boolean()
  def stale?(mtime_ms), do: memory_age_days(mtime_ms) > 1
end
