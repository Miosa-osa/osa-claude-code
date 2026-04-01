defmodule ClaudeCode.Utils.Shell.OutputLimits do
  @moduledoc """
  Bash tool output length limits.

  Ported from `src/utils/shell/outputLimits.ts`.

  Provides constants and a function for determining the maximum output length
  for bash command execution. The limit is read from the
  `BASH_MAX_OUTPUT_LENGTH` environment variable if set, clamped to
  `@upper_limit`. Defaults to `@default` when the variable is absent or
  invalid.
  """

  @upper_limit 150_000
  @default 30_000

  @doc "Absolute upper bound for `BASH_MAX_OUTPUT_LENGTH`."
  @spec bash_max_output_upper_limit() :: pos_integer()
  def bash_max_output_upper_limit, do: @upper_limit

  @doc "Default value for `BASH_MAX_OUTPUT_LENGTH` when not set."
  @spec bash_max_output_default() :: pos_integer()
  def bash_max_output_default, do: @default

  @doc """
  Return the effective maximum output length for bash command execution.

  Reads `BASH_MAX_OUTPUT_LENGTH` from the environment. Valid values are
  integers in the range `[1, #{@upper_limit}]`. Out-of-range or
  non-integer values fall back to the default `#{@default}`.
  """
  @spec get_max_output_length() :: pos_integer()
  def get_max_output_length do
    case System.get_env("BASH_MAX_OUTPUT_LENGTH") do
      nil ->
        @default

      raw ->
        case Integer.parse(String.trim(raw)) do
          {n, ""} when n >= 1 and n <= @upper_limit ->
            n

          {n, ""} when n > @upper_limit ->
            @upper_limit

          _ ->
            @default
        end
    end
  end
end
