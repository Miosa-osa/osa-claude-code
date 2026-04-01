defmodule ClaudeCode.Utils.MessagePredicates do
  @moduledoc """
  Predicate functions for distinguishing message types in conversations.

  Ported from: src/utils/messagePredicates.ts

  ## Overview

  `tool_result` messages share the `type: "user"` discriminant with ordinary
  human turns — the difference is the presence of a `tool_use_result` / `isMeta`
  field.  Checking `type == "user"` alone produces miscounts and misrouting.

  ## Key Functions

    * `human_turn?/1` — `true` for genuine human-turn messages (not tool results
      or meta messages).
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns `true` when `message` represents a genuine human turn.

  A human turn satisfies **all** of:
  - `type` is `"user"` (or `:user`)
  - `is_meta` / `"isMeta"` is falsy
  - `tool_use_result` / `"toolUseResult"` is absent / `nil`

  ## Examples

      iex> alias ClaudeCode.Utils.MessagePredicates
      iex> MessagePredicates.human_turn?(%{"type" => "user"})
      true

      iex> MessagePredicates.human_turn?(%{"type" => "user", "toolUseResult" => %{}})
      false

      iex> MessagePredicates.human_turn?(%{"type" => "assistant"})
      false
  """
  @spec human_turn?(map()) :: boolean()
  def human_turn?(message) when is_map(message) do
    type = Map.get(message, :type) || Map.get(message, "type")
    is_meta = Map.get(message, :is_meta) || Map.get(message, "isMeta")
    tool_use_result = Map.get(message, :tool_use_result) || Map.get(message, "toolUseResult")

    type in [:user, "user"] and
      not truthy?(is_meta) and
      is_nil(tool_use_result)
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp truthy?(nil), do: false
  defp truthy?(false), do: false
  defp truthy?(_), do: true
end
