defmodule ClaudeCode.Utils.SystemPromptType do
  @moduledoc """
  Branded type for system prompt arrays.

  Ported from: src/utils/systemPromptType.ts

  ## Overview

  A thin wrapper that tags a list of strings as a validated system-prompt
  value.  The `:__brand` key serves as a documentation marker; in Elixir
  there is no compile-time enforcement, but the type spec communicates intent.

  ## Usage

      alias ClaudeCode.Utils.SystemPromptType

      prompt = SystemPromptType.as_system_prompt(["You are a helpful assistant."])
  """

  @typedoc "A list of strings that have been validated as a system prompt."
  @type t :: [String.t()]

  @doc """
  Wraps a list of strings as a system prompt value.

  In the TypeScript original this performs a branded type cast; here it
  validates that every element is a binary string and returns the list.

  ## Examples

      iex> ClaudeCode.Utils.SystemPromptType.as_system_prompt(["Hello"])
      ["Hello"]
  """
  @spec as_system_prompt([String.t()]) :: t()
  def as_system_prompt(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1) do
      value
    else
      raise ArgumentError, "system prompt must be a list of strings"
    end
  end
end
