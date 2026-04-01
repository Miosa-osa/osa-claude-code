defmodule ClaudeCode.Utils.ContentArray do
  @moduledoc """
  Utilities for inserting blocks into Anthropic API content arrays.

  Ported from: src/utils/contentArray.ts

  ## Overview

  Provides `insert_block_after_tool_results/2` for positioning supplementary
  content (e.g. cache-editing directives) inside user-message content arrays.

  ### Placement rules

    1. If `tool_result` blocks exist → insert after the last one.
    2. Otherwise → insert before the last block.
    3. If the inserted block would become the final element, a text
       continuation `%{"type" => "text", "text" => "."}` is appended
       (some APIs require the prompt not to end with non-text content).

  ## Key Functions

    * `insert_block_after_tool_results/2` — Returns the modified content list.
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Inserts `block` into `content` after the last `tool_result` block.

  Returns the modified list (pure — does not mutate the input).

  ## Parameters

    * `content` — List of content block maps.
    * `block` — The block to insert.

  ## Examples

      iex> alias ClaudeCode.Utils.ContentArray
      iex> content = [
      ...>   %{"type" => "tool_result", "content" => "ok"},
      ...>   %{"type" => "text", "text" => "done"}
      ...> ]
      iex> extra = %{"type" => "cache_control", "data" => "x"}
      iex> result = ContentArray.insert_block_after_tool_results(content, extra)
      iex> Enum.at(result, 1)
      %{"type" => "cache_control", "data" => "x"}
  """
  @spec insert_block_after_tool_results([map()], map()) :: [map()]
  def insert_block_after_tool_results(content, block) when is_list(content) do
    last_tool_result_index =
      content
      |> Enum.with_index()
      |> Enum.reduce(-1, fn {item, i}, acc ->
        if is_map(item) and Map.get(item, "type") == "tool_result" do
          i
        else
          acc
        end
      end)

    if last_tool_result_index >= 0 do
      insert_pos = last_tool_result_index + 1
      inserted = List.insert_at(content, insert_pos, block)

      # Append a text continuation when the inserted block is now the last element.
      if insert_pos == length(inserted) - 1 do
        inserted ++ [%{"type" => "text", "text" => "."}]
      else
        inserted
      end
    else
      # No tool_result blocks — insert before the last block.
      insert_index = max(0, length(content) - 1)
      List.insert_at(content, insert_index, block)
    end
  end
end
