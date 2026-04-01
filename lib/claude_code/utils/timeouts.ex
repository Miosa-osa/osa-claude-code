defmodule ClaudeCode.Utils.Timeouts do
  @moduledoc """
  Bash operation timeout constants and helpers.

  Ported from: src/utils/timeouts.ts

  ## Overview

  Provides `get_default_bash_timeout_ms/0` and `get_max_bash_timeout_ms/0`
  for resolving the bash tool timeout values from environment variables with
  safe defaults.

  ## Constants

    * Default timeout: 120,000 ms (2 minutes)
    * Maximum timeout: 600,000 ms (10 minutes)

  ## Environment Variables

    * `BASH_DEFAULT_TIMEOUT_MS` — Override default timeout (must be > 0).
    * `BASH_MAX_TIMEOUT_MS` — Override max timeout (must be ≥ default).

  ## Key Functions

    * `get_default_bash_timeout_ms/0` — Returns the configured default timeout.
    * `get_max_bash_timeout_ms/0` — Returns the configured maximum timeout.
  """

  @default_timeout_ms 120_000
  @max_timeout_ms 600_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns the default bash operation timeout in milliseconds.

  Reads `BASH_DEFAULT_TIMEOUT_MS`; falls back to `#{@default_timeout_ms}` ms.

  ## Examples

      iex> ClaudeCode.Utils.Timeouts.get_default_bash_timeout_ms() >= 120_000
      true
  """
  @spec get_default_bash_timeout_ms() :: pos_integer()
  def get_default_bash_timeout_ms do
    case parse_positive_int(System.get_env("BASH_DEFAULT_TIMEOUT_MS")) do
      {:ok, n} -> n
      :error -> @default_timeout_ms
    end
  end

  @doc """
  Returns the maximum bash operation timeout in milliseconds.

  Reads `BASH_MAX_TIMEOUT_MS`; the result is always at least
  `get_default_bash_timeout_ms/0`.

  Falls back to `#{@max_timeout_ms}` ms (or the configured default, whichever
  is larger).
  """
  @spec get_max_bash_timeout_ms() :: pos_integer()
  def get_max_bash_timeout_ms do
    default = get_default_bash_timeout_ms()

    case parse_positive_int(System.get_env("BASH_MAX_TIMEOUT_MS")) do
      {:ok, n} -> max(n, default)
      :error -> max(@max_timeout_ms, default)
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec parse_positive_int(String.t() | nil) :: {:ok, pos_integer()} | :error
  defp parse_positive_int(nil), do: :error
  defp parse_positive_int(""), do: :error

  defp parse_positive_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end
end
