defmodule ClaudeCode.Constants.ToolLimits do
  @moduledoc """
  Constants related to tool result size limits.

  Ported from src/constants/toolLimits.ts.
  """

  @doc """
  Default maximum size in characters for tool results before they get
  persisted to disk.

  When exceeded, the result is saved to a file and the model receives a
  preview with the file path instead of the full content.

  Individual tools may declare a lower `max_result_size_chars`, but this
  constant acts as a system-wide cap regardless of what tools declare.
  """
  def default_max_result_size_chars, do: 50_000

  @doc """
  Maximum size for tool results in tokens.

  Based on analysis of tool result sizes, set to a reasonable upper bound
  to prevent excessively large tool results from consuming too much context.

  Approximately 400 KB of text (assuming ~4 bytes per token).
  """
  def max_tool_result_tokens, do: 100_000

  @doc """
  Bytes per token estimate for calculating token count from byte size.

  This is a conservative estimate — actual token count may vary.
  """
  def bytes_per_token, do: 4

  @doc """
  Maximum size for tool results in bytes.

  Derived from `max_tool_result_tokens/0 * bytes_per_token/0`.
  """
  def max_tool_result_bytes, do: max_tool_result_tokens() * bytes_per_token()

  @doc """
  Default maximum aggregate size in characters for `tool_result` blocks
  within a **single** user message (one turn's batch of parallel tool results).

  When a message's blocks together exceed this, the largest blocks in that
  message are persisted to disk and replaced with previews until under budget.
  Messages are evaluated independently — a 150 K result in one turn and a
  150 K result in the next are both untouched.

  This prevents N parallel tools from each hitting the per-tool max and
  collectively producing e.g. 10 × 40 K = 400 K in one turn's user message.

  Overridable at runtime via GrowthBook flag `tengu_hawthorn_window` — see
  `getPerMessageBudgetLimit()` in the TypeScript source.
  """
  def max_tool_results_per_message_chars, do: 200_000

  @doc """
  Maximum character length for tool summary strings in compact views.

  Used by `getToolUseSummary()` implementations to truncate long inputs for
  display in grouped agent rendering.
  """
  def tool_summary_max_length, do: 50
end
