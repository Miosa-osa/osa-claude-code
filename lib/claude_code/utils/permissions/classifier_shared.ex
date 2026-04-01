defmodule ClaudeCode.Utils.Permissions.ClassifierShared do
  @moduledoc """
  Shared infrastructure for classifier-based permission systems.

  Ported from: src/utils/permissions/classifierShared.ts

  This module provides common types and utilities used by both:
  - `ClassifierDecision` (semantic Bash command matching)
  - `YoloClassifier` (YOLO / auto-mode security classification)

  The helpers here work against structured API response content rather than
  raw JSON, so they are safe to call from any context.
  """

  @doc """
  Extracts a tool-use block by name from a list of API content blocks.

  Returns the block map if found and has `type: "tool_use"`, otherwise `nil`.
  """
  @spec extract_tool_use_block([map()], String.t()) :: map() | nil
  def extract_tool_use_block(content, tool_name) do
    Enum.find(content, fn block ->
      Map.get(block, :type) == "tool_use" and Map.get(block, :name) == tool_name
    end)
  end

  @doc """
  Validates and returns the input from a tool-use block using the given
  validation function.

  `validate_fn` receives the raw input map and should return `{:ok, parsed}`
  or `{:error, reason}`.

  Returns `{:ok, parsed}` on success, `{:error, reason}` on validation failure,
  or `{:error, :no_tool_use_block}` if the block is `nil`.
  """
  @spec parse_classifier_response(map() | nil, (map() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def parse_classifier_response(nil, _validate_fn) do
    {:error, :no_tool_use_block}
  end

  def parse_classifier_response(tool_use_block, validate_fn) do
    validate_fn.(Map.get(tool_use_block, :input, %{}))
  end
end
