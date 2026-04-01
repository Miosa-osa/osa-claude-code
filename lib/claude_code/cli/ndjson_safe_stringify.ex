defmodule ClaudeCode.CLI.NdjsonSafeStringify do
  @moduledoc """
  JSON serialisation safe for newline-delimited (NDJSON) transports.

  Ported from: src/cli/ndjsonSafeStringify.ts

  ## Problem

  JSON allows U+2028 (LINE SEPARATOR) and U+2029 (PARAGRAPH SEPARATOR) to
  appear raw inside string values.  However the ECMA-262 spec (§11.3) treats
  both as line terminators.  Any receiver that splits the NDJSON stream on
  line boundaries — including Node's `ProcessTransport` and many log
  aggregation pipelines — will cut the JSON mid-string and silently drop the
  truncated fragment.

  ## Solution

  Replace any raw U+2028 / U+2029 characters inside the serialised JSON with
  their `\\uXXXX` escape equivalents.  The output is still valid JSON and
  parses to the same value, but can never be mistaken for a line terminator
  by any receiver.

  This mirrors what ES2019's "Subsume JSON" proposal and Node's
  `util.inspect` do.
  """

  @line_sep "\u2028"
  @para_sep "\u2029"

  @doc """
  Serialise `value` to JSON and escape U+2028 / U+2029 in the result.

  Raises `Jason.EncodeError` if `value` cannot be serialised.
  """
  @spec ndjson_safe_stringify(term()) :: String.t()
  def ndjson_safe_stringify(value) do
    value
    |> Jason.encode!()
    |> escape_js_line_terminators()
  end

  @doc """
  Escape U+2028 and U+2029 in an already-serialised JSON string.
  """
  @spec escape_js_line_terminators(String.t()) :: String.t()
  def escape_js_line_terminators(json) do
    json
    |> String.replace(@line_sep, "\\u2028")
    |> String.replace(@para_sep, "\\u2029")
  end
end
