defmodule ClaudeCode.Context.PromptOverlayContext do
  @moduledoc """
  Portal for content that floats above the prompt input.

  In the TypeScript source, `FullscreenLayout` uses two React context pairs
  to render content outside its bottom-slot's `overflowY:hidden` clip:

  - **Data / setter pair** — structured suggestion data written by
    `PromptInputFooter`.
  - **Dialog / setter pair** — an arbitrary UI node (e.g. `AutoModeOptInDialog`)
    written by `PromptInput`.

  In Elixir there is no Ink render tree at this level.  This module stores the
  overlay data in the calling process's dictionary so that a renderer process
  can read it synchronously.  For multi-process scenarios, use the `GenServer`
  variant (`use_gen_server: true` option) or delegate to `ClaudeCode.State.Store`.

  Ported from: src/context/promptOverlayContext.tsx
  """

  @type suggestion_item :: %{
          label: String.t(),
          description: String.t() | nil,
          value: term()
        }

  @type prompt_overlay_data :: %{
          suggestions: [suggestion_item()],
          selected_suggestion: non_neg_integer(),
          max_column_width: non_neg_integer() | nil
        }

  @data_key {__MODULE__, :data}
  @dialog_key {__MODULE__, :dialog}

  # ── Suggestion overlay ──────────────────────────────────────────────────

  @doc """
  Sets the prompt overlay suggestion data.

  Analogous to calling `useSetPromptOverlay(data)` in the TypeScript source.
  Pass `nil` to clear the overlay.
  """
  @spec set_prompt_overlay(prompt_overlay_data() | nil) :: :ok
  def set_prompt_overlay(data) do
    :persistent_term.put(@data_key, data)
    :ok
  end

  @doc """
  Returns the current prompt overlay suggestion data, or `nil`.

  Analogous to `usePromptOverlay()`.
  """
  @spec get_prompt_overlay() :: prompt_overlay_data() | nil
  def get_prompt_overlay do
    :persistent_term.get(@data_key, nil)
  end

  @doc """
  Clears the prompt overlay suggestion data.
  """
  @spec clear_prompt_overlay() :: :ok
  def clear_prompt_overlay, do: set_prompt_overlay(nil)

  # ── Dialog overlay ──────────────────────────────────────────────────────

  @doc """
  Sets an arbitrary dialog term to float above the prompt.

  Analogous to calling `useSetPromptOverlayDialog(node)` in the TypeScript
  source.  Pass `nil` to clear.
  """
  @spec set_prompt_overlay_dialog(term()) :: :ok
  def set_prompt_overlay_dialog(node) do
    :persistent_term.put(@dialog_key, node)
    :ok
  end

  @doc """
  Returns the current dialog overlay, or `nil`.

  Analogous to `usePromptOverlayDialog()`.
  """
  @spec get_prompt_overlay_dialog() :: term()
  def get_prompt_overlay_dialog do
    :persistent_term.get(@dialog_key, nil)
  end

  @doc """
  Clears the dialog overlay.
  """
  @spec clear_prompt_overlay_dialog() :: :ok
  def clear_prompt_overlay_dialog, do: set_prompt_overlay_dialog(nil)
end
