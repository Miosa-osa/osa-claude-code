defmodule ClaudeCode.Commands.Vim do
  @moduledoc """
  /vim command — toggle between normal (readline) and vim editor modes.

  Ported from: src/commands/vim/vim.ts

  Reads the current `editorMode` from global config, toggles between
  `"normal"` and `"vim"`, persists the change, and returns a confirmation
  message. The legacy `"emacs"` value is treated as `"normal"` for backward
  compatibility with older configs.
  """

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Utils.Config

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Toggle the editor mode. Returns `{:ok, message}`.
  """
  @spec call() :: {:ok, String.t()}
  def call do
    config = Config.get_global()
    current_mode = normalize_mode(config[:editor_mode] || "normal")

    new_mode = if current_mode == "normal", do: "vim", else: "normal"

    Config.save_global(fn current ->
      Map.put(current, :editor_mode, new_mode)
    end)

    Analytics.log_event("tengu_editor_mode_changed", %{
      mode: new_mode,
      source: "command"
    })

    message =
      if new_mode == "vim" do
        "Editor mode set to vim. Use Escape key to toggle between INSERT and NORMAL modes."
      else
        "Editor mode set to normal. Using standard (readline) keyboard bindings."
      end

    {:ok, message}
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  # Treat the old "emacs" value as "normal" for backward compatibility.
  defp normalize_mode("emacs"), do: "normal"
  defp normalize_mode(mode), do: mode
end
