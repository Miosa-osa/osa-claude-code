defmodule ClaudeCode.Hooks.InputHooks do
  @moduledoc """
  Text input, clipboard, and history navigation hooks.

  Ports the following TypeScript hooks:
  - useTextInput.ts — full Emacs-keybinding text input state machine
  - useVimInput.ts — Vim modal input state machine (wraps useTextInput)
  - useArrowKeyHistory.tsx — up/down arrow command history navigation
  - useHistorySearch.ts — Ctrl+R incremental history search
  - useSearchInput.ts — search/filter text input (kill ring, yank, cursor)
  - usePasteHandler.ts — clipboard paste + image paste detection
  - useCopyOnSelect.ts — copy selection to clipboard on mouse select
  - useTypeahead.tsx — slash-command / file / agent typeahead
  - usePromptSuggestion.ts — AI-generated prompt ghost text suggestion
  - useClipboardImageHint.ts — shows a hint when clipboard contains an image

  In Elixir:
  - Input state is a pure struct held in GenServer/Agent state
  - Key events are dispatched from the CLI input loop
  - History is read from `ClaudeCode.History`
  - Clipboard access via `ClaudeCode.Utils.Clipboard`
  - Kill ring is a module-level ETS table (shared across sessions)
  - Typeahead suggestions are computed on-demand (no React memos)
  """

  require Logger

  # ---------------------------------------------------------------------------
  # useArrowKeyHistory — history navigation
  # ---------------------------------------------------------------------------

  @type history_nav_state :: %{
          is_navigating: boolean(),
          current_index: integer(),
          saved_input: String.t()
        }

  @doc """
  Returns initial history navigation state.

  Replaces: initial state in useArrowKeyHistory.tsx
  """
  @spec initial_history_nav_state() :: history_nav_state()
  def initial_history_nav_state do
    %{is_navigating: false, current_index: -1, saved_input: ""}
  end

  @doc """
  Navigates history up (arrow up → older) or down (arrow down → newer).

  Returns `{new_state, input_to_display | :restore_saved}`.
  - `:restore_saved` means "restore the text the user was typing before navigating"

  Replaces: up/down arrow handling in useArrowKeyHistory.tsx
  """
  @spec navigate_history(
          state :: history_nav_state(),
          direction :: :up | :down,
          current_input :: String.t(),
          history :: [map()]
        ) :: {history_nav_state(), String.t() | :restore_saved}
  def navigate_history(state, :up, current_input, history) do
    # Save current input before starting navigation
    saved = if not state.is_navigating, do: current_input, else: state.saved_input

    next_idx = state.current_index + 1
    max_idx = length(history) - 1

    if next_idx > max_idx do
      # Already at oldest entry
      {%{state | saved_input: saved, is_navigating: true}, current_input}
    else
      entry = Enum.at(history, next_idx)
      new_state = %{state | is_navigating: true, current_index: next_idx, saved_input: saved}
      {new_state, entry.text}
    end
  end

  def navigate_history(state, :down, _current_input, _history) do
    if not state.is_navigating do
      {state, :restore_saved}
    else
      new_idx = state.current_index - 1

      if new_idx < 0 do
        new_state = %{state | is_navigating: false, current_index: -1}
        {new_state, :restore_saved}
      else
        {%{state | current_index: new_idx}, state.saved_input}
      end
    end
  end

  @doc """
  Resets history navigation state (e.g. on submit or Escape).

  Replaces: reset in useArrowKeyHistory.tsx
  """
  @spec reset_history_nav(state :: history_nav_state()) :: history_nav_state()
  def reset_history_nav(_state), do: initial_history_nav_state()

  # ---------------------------------------------------------------------------
  # useHistorySearch — Ctrl+R incremental history search
  # ---------------------------------------------------------------------------

  @type history_search_state :: %{
          is_searching: boolean(),
          query: String.t(),
          match: map() | nil,
          failed_match: boolean()
        }

  @doc """
  Returns initial history search state.

  Replaces: initial state in useHistorySearch.ts
  """
  @spec initial_history_search_state() :: history_search_state()
  def initial_history_search_state do
    %{is_searching: false, query: "", match: nil, failed_match: false}
  end

  @doc """
  Updates the history search query and finds the best matching entry.

  Replaces: setHistoryQuery + search logic in useHistorySearch.ts
  """
  @spec search_history(
          state :: history_search_state(),
          query :: String.t(),
          history :: [map()]
        ) :: history_search_state()
  def search_history(state, query, history) do
    if query == "" do
      %{state | query: "", match: nil, failed_match: false}
    else
      match =
        Enum.find(history, fn entry ->
          String.contains?(String.downcase(entry.text), String.downcase(query))
        end)

      %{state | query: query, match: match, failed_match: is_nil(match)}
    end
  end

  @doc """
  Accepts the current history search match, resetting search state.

  Replaces: Enter in history search from useHistorySearch.ts
  """
  @spec accept_history_search(state :: history_search_state()) ::
          {history_search_state(), map() | nil}
  def accept_history_search(%{match: match} = state) do
    {%{state | is_searching: false, query: "", match: nil, failed_match: false}, match}
  end

  # ---------------------------------------------------------------------------
  # usePasteHandler — clipboard paste + image paste
  # ---------------------------------------------------------------------------

  @paste_threshold 3

  @doc """
  Determines whether the given input string looks like a clipboard paste
  (multi-line or longer than paste threshold).

  Replaces: PASTE_THRESHOLD check from usePasteHandler.ts
  """
  @spec looks_like_paste?(input :: String.t()) :: boolean()
  def looks_like_paste?(input) do
    String.contains?(input, "\n") or
      String.length(input) >= @paste_threshold
  end

  @doc """
  Reads the current clipboard image if any.
  Returns `{:ok, %{data: base64, media_type: mt}}` or `{:error, :no_image}`.

  Replaces: getImageFromClipboard() from usePasteHandler.ts
  """
  @spec get_clipboard_image() :: {:ok, map()} | {:error, :no_image | term()}
  def get_clipboard_image do
    ClaudeCode.Utils.Clipboard.get_image()
  end

  @doc """
  Attempts to read an image from a file path (drag-and-drop support).

  Replaces: tryReadImageFromPath() from usePasteHandler.ts
  """
  @spec try_read_image_from_path(path :: String.t()) :: {:ok, map()} | {:error, term()}
  def try_read_image_from_path(path) do
    ClaudeCode.Utils.Clipboard.try_read_image_from_path(path)
  end

  # ---------------------------------------------------------------------------
  # useCopyOnSelect — copy selection to clipboard
  # ---------------------------------------------------------------------------

  @doc """
  Copies the given text to the clipboard.

  Replaces: useCopyOnSelect.ts
  """
  @spec copy_to_clipboard(text :: String.t()) :: :ok | {:error, term()}
  def copy_to_clipboard(text) do
    ClaudeCode.Utils.Clipboard.copy(text)
  end

  # ---------------------------------------------------------------------------
  # usePromptSuggestion — AI ghost text suggestion
  # ---------------------------------------------------------------------------

  @type prompt_suggestion_state :: %{
          text: String.t() | nil,
          prompt_id: String.t() | nil,
          shown_at: integer() | nil,
          accepted_at: integer() | nil,
          generation_request_id: String.t() | nil
        }

  @doc """
  Returns initial prompt suggestion state.

  Replaces: initial state in usePromptSuggestion.ts
  """
  @spec initial_prompt_suggestion_state() :: prompt_suggestion_state()
  def initial_prompt_suggestion_state do
    %{
      text: nil,
      prompt_id: nil,
      shown_at: nil,
      accepted_at: nil,
      generation_request_id: nil
    }
  end

  @doc """
  Marks the current suggestion as shown (for analytics).

  Replaces: markShown() from usePromptSuggestion.ts
  """
  @spec mark_suggestion_shown(state :: prompt_suggestion_state()) :: prompt_suggestion_state()
  def mark_suggestion_shown(state) do
    %{state | shown_at: System.monotonic_time(:millisecond)}
  end

  @doc """
  Marks the current suggestion as accepted.

  Replaces: markAccepted() from usePromptSuggestion.ts
  """
  @spec mark_suggestion_accepted(state :: prompt_suggestion_state()) :: prompt_suggestion_state()
  def mark_suggestion_accepted(state) do
    %{state | accepted_at: System.monotonic_time(:millisecond)}
  end

  @doc """
  Logs the suggestion outcome at submission time and resets the suggestion state.
  Returns the reset state.

  Replaces: logOutcomeAtSubmission() from usePromptSuggestion.ts
  """
  @spec log_suggestion_outcome(
          state :: prompt_suggestion_state(),
          final_input :: String.t(),
          skip_reset :: boolean()
        ) :: prompt_suggestion_state()
  def log_suggestion_outcome(%{text: nil} = state, _final_input, _skip_reset), do: state

  def log_suggestion_outcome(state, final_input, skip_reset) do
    outcome =
      cond do
        state.accepted_at != nil ->
          if String.starts_with?(final_input, state.text || ""),
            do: "accepted_full",
            else: "accepted_partial"

        state.shown_at != nil ->
          "rejected"

        true ->
          "not_shown"
      end

    ClaudeCode.Services.Analytics.log_event("tengu_prompt_suggestion_outcome", %{
      outcome: outcome,
      prompt_id: state.prompt_id
    })

    if skip_reset, do: state, else: initial_prompt_suggestion_state()
  end

  # ---------------------------------------------------------------------------
  # useClipboardImageHint — clipboard image hint
  # ---------------------------------------------------------------------------

  @clipboard_check_interval_ms 2_000

  @doc """
  Checks if the clipboard currently contains an image.
  Used to show a hint "Press Ctrl+V to paste image".

  Replaces: useClipboardImageHint.ts
  """
  @spec clipboard_has_image?() :: boolean()
  def clipboard_has_image? do
    match?({:ok, _}, get_clipboard_image())
  end

  @doc """
  Schedules a clipboard image check.

  Replaces: polling interval in useClipboardImageHint.ts
  """
  @spec schedule_clipboard_check() :: reference()
  def schedule_clipboard_check do
    Process.send_after(self(), :clipboard_image_check, @clipboard_check_interval_ms)
  end
end
