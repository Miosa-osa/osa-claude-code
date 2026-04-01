defmodule ClaudeCode.Constants.ErrorIds do
  @moduledoc """
  Error IDs for tracking error sources in production.

  These IDs are obfuscated identifiers that help trace which log/error call
  generated an error.

  ADDING A NEW ERROR TYPE:
  1. Add a module attribute based on Next ID.
  2. Increment Next ID.
  Next ID: 346

  Ported from: src/constants/errorIds.ts
  """

  @e_tool_use_summary_generation_failed 344

  @doc "Error ID: tool-use summary generation failed."
  def e_tool_use_summary_generation_failed, do: @e_tool_use_summary_generation_failed
end
