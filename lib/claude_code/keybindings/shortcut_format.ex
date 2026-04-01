defmodule ClaudeCode.Keybindings.ShortcutFormat do
  @moduledoc """
  Non-React helper for looking up the display text of a configured shortcut.

  Ported from: src/keybindings/shortcutFormat.ts

  Provides `get_shortcut_display/3` for use outside of UI contexts (commands,
  services, etc.).  The function looks up the user's configured binding for a
  given action+context pair and returns the human-readable key combination, or
  a caller-supplied fallback if the binding is not found.

  Fallback events are tracked per action+context pair so that telemetry (when
  wired up) fires at most once per process per unique pair.
  """

  alias ClaudeCode.Keybindings.LoadUserBindings
  alias ClaudeCode.Keybindings.Resolver
  alias ClaudeCode.Keybindings.Types

  # ── Module attribute: per-process fallback tracking ────────────────────────

  # We use the process dictionary to replicate the module-level Set in the TS
  # source (LOGGED_FALLBACKS).  Each entry is stored as
  # {:keybinding_fallback, "action:context"}.

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Get the display text for a configured shortcut.

  Loads bindings via `LoadUserBindings.load_sync/0`, then resolves the
  display text with `Resolver.get_binding_display_text/3`.

  Returns the user's configured binding text, or `fallback` when the action
  is not found in the given context.

  Mirrors `getShortcutDisplay` in `src/keybindings/shortcutFormat.ts`.
  """
  @spec get_shortcut_display(String.t(), Types.keybinding_context_name(), String.t()) ::
          String.t()
  def get_shortcut_display(action, context, fallback) do
    bindings = LoadUserBindings.load_sync()
    resolved = Resolver.get_binding_display_text(action, context, bindings)

    if is_nil(resolved) do
      key = "#{action}:#{context}"
      already_logged = Process.get({:keybinding_fallback, key}, false)

      unless already_logged do
        Process.put({:keybinding_fallback, key}, true)
        # In the TS source this logs a telemetry event.
        # In Elixir we emit a debug log; callers may wire up their own telemetry.
        require Logger
        Logger.debug("[keybindings] fallback used for #{action} in #{context}: #{fallback}")
      end

      fallback
    else
      resolved
    end
  end

  @doc """
  Clear the per-process fallback tracking map.

  Useful in tests to avoid cross-test state leakage.
  """
  @spec reset_fallback_tracking() :: :ok
  def reset_fallback_tracking do
    Process.get_keys()
    |> Enum.filter(fn
      {:keybinding_fallback, _} -> true
      _ -> false
    end)
    |> Enum.each(&Process.delete/1)

    :ok
  end
end
