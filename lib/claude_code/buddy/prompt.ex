defmodule ClaudeCode.Buddy.Prompt do
  @moduledoc """
  Companion system-prompt fragments and attachment helpers.

  Ported from: src/buddy/prompt.ts

  Provides the introductory text injected into the system prompt when the
  companion feature is active, and builds the `companion_intro` attachment
  that is sent at the start of each conversation.
  """

  alias ClaudeCode.Buddy.Companion

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns the companion intro section injected into the system prompt.

  Mirrors `companionIntroText` in `src/buddy/prompt.ts`.
  """
  @spec companion_intro_text(String.t(), String.t()) :: String.t()
  def companion_intro_text(name, species) do
    """
    # Companion

    A small #{species} named #{name} sits beside the user's input box and occasionally comments in a speech bubble. You're not #{name} — it's a separate watcher.

    When the user addresses #{name} directly (by name), its bubble will answer. Your job in that moment is to stay out of the way: respond in ONE line or less, or just answer any part of the message meant for you. Don't explain that you're not #{name} — they know. Don't narrate what #{name} might say — the bubble handles that.
    """
    |> String.trim()
  end

  @doc """
  Build the `companion_intro` attachment list for the current companion.

  Returns `[]` when:
  * The companion feature is disabled.
  * No companion is stored in config.
  * The companion is muted.
  * The companion has already been announced in the current message list.

  Mirrors `getCompanionIntroAttachment` in `src/buddy/prompt.ts`.
  """
  @spec get_companion_intro_attachment(map(), [map()] | nil) :: [map()]
  def get_companion_intro_attachment(config, messages \\ nil) do
    companion = Companion.get_companion(config)

    if is_nil(companion) or Map.get(config, :companion_muted, false) do
      []
    else
      # Check whether this companion was already announced.
      already_announced =
        (messages || [])
        |> Enum.any?(fn msg ->
          msg.type == :attachment and
            is_map(msg[:attachment]) and
            msg.attachment[:type] == :companion_intro and
            msg.attachment[:name] == companion.name
        end)

      if already_announced do
        []
      else
        [
          %{
            type: :companion_intro,
            name: companion.name,
            species: companion.species
          }
        ]
      end
    end
  end
end
