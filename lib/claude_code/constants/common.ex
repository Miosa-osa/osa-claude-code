defmodule ClaudeCode.Constants.Common do
  @moduledoc """
  Common utility functions shared across constants.

  Ported from: src/constants/common.ts
  """

  @doc """
  Returns the local date in ISO format (YYYY-MM-DD).

  Respects the `CLAUDE_CODE_OVERRIDE_DATE` environment variable for testing.
  """
  @spec get_local_iso_date() :: String.t()
  def get_local_iso_date do
    case System.get_env("CLAUDE_CODE_OVERRIDE_DATE") do
      nil ->
        Date.utc_today() |> Date.to_iso8601()

      override ->
        override
    end
  end

  @doc """
  Returns the session start date, memoised for prompt-cache stability.

  Captures the date once at session start so that midnight rollovers do not
  bust the cached prefix mid-session.
  """
  @spec get_session_start_date() :: String.t()
  def get_session_start_date do
    case :persistent_term.get({__MODULE__, :session_start_date}, :undefined) do
      :undefined ->
        date = get_local_iso_date()
        :persistent_term.put({__MODULE__, :session_start_date}, date)
        date

      date ->
        date
    end
  end

  @doc """
  Returns "Month YYYY" (e.g. "February 2026") in the current locale.

  Changes monthly, not daily — used in tool prompts to minimise cache busting.
  """
  @spec get_local_month_year() :: String.t()
  def get_local_month_year do
    date =
      case System.get_env("CLAUDE_CODE_OVERRIDE_DATE") do
        nil -> Date.utc_today()
        override -> Date.from_iso8601!(override)
      end

    month_name =
      case date.month do
        1 -> "January"
        2 -> "February"
        3 -> "March"
        4 -> "April"
        5 -> "May"
        6 -> "June"
        7 -> "July"
        8 -> "August"
        9 -> "September"
        10 -> "October"
        11 -> "November"
        12 -> "December"
      end

    "#{month_name} #{date.year}"
  end
end
