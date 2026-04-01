defmodule ClaudeCode.Services.RemoteManagedSettings.SecurityCheck do
  @moduledoc """
  Security check for incoming remote-managed settings.

  Detects dangerous settings changes (e.g. hooks, tool allow-lists) and
  obtains user approval before applying them. In non-interactive mode the
  check is skipped and the settings are accepted automatically.

  ## Result values

  - `:approved`        — user accepted the changes (or no check was needed)
  - `:rejected`        — user declined; caller must not apply settings
  - `:no_check_needed` — no dangerous settings, or nothing changed

  ## Extension points

  The dangerous-settings detection and interactive approval dialog are
  provided through injected functions so that UI code can be kept out of
  this module:

  - `:dangerous_settings_fn` — `fun(map()) :: boolean()` — returns `true`
    when the settings map contains entries that require user approval.
  - `:dangerous_settings_changed_fn` — `fun(map() | nil, map()) :: boolean()`
    — returns `true` when the dangerous settings differ between the cached
    and new versions.
  - `:security_dialog_fn` — `fun(map()) :: :approved | :rejected` — shows
    the interactive dialog and returns the user's choice.
  - `:is_interactive_fn` — `fun() :: boolean()` — returns `true` when stdin
    is attached to a terminal.

  All four are looked up via `Application.get_env(:claude_code, key)`.

  Ported from: src/services/remoteManagedSettings/securityCheck.tsx
  """

  alias ClaudeCode.Services.Analytics

  # ── Types ─────────────────────────────────────────────────────────────────

  @type security_check_result :: :approved | :rejected | :no_check_needed

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Check whether `new_settings` contains dangerous changes that need approval.

  - Returns `:no_check_needed` when no dangerous settings are present or
    nothing has changed since `cached_settings`.
  - Returns `:no_check_needed` in non-interactive mode (consistent with the
    trust dialog).
  - Otherwise shows a blocking dialog and returns `:approved` or `:rejected`.
  """
  @spec check_managed_settings_security(
          cached_settings :: map() | nil,
          new_settings :: map() | nil
        ) :: security_check_result()
  def check_managed_settings_security(cached_settings, new_settings) do
    cond do
      is_nil(new_settings) ->
        :no_check_needed

      not has_dangerous_settings?(new_settings) ->
        :no_check_needed

      not dangerous_settings_changed?(cached_settings, new_settings) ->
        :no_check_needed

      not is_interactive?() ->
        :no_check_needed

      true ->
        Analytics.log_event("tengu_managed_settings_security_dialog_shown", %{})
        show_security_dialog(new_settings)
    end
  end

  @doc """
  Handle a security check result.

  Returns `true` when processing should continue (`:approved` or
  `:no_check_needed`). Returns `false` when the user rejected the settings;
  callers should abort the settings-apply step.
  """
  @spec handle_security_check_result(result :: security_check_result()) :: boolean()
  def handle_security_check_result(:rejected), do: false
  def handle_security_check_result(_result), do: true

  # ── Private ────────────────────────────────────────────────────────────────

  defp has_dangerous_settings?(settings) do
    case Application.get_env(:claude_code, :dangerous_settings_fn) do
      f when is_function(f, 1) -> f.(settings)
      _ -> false
    end
  end

  defp dangerous_settings_changed?(cached, new_settings) do
    case Application.get_env(:claude_code, :dangerous_settings_changed_fn) do
      f when is_function(f, 2) -> f.(cached, new_settings)
      _ -> false
    end
  end

  defp is_interactive? do
    case Application.get_env(:claude_code, :is_interactive_fn) do
      f when is_function(f, 0) -> f.()
      _ -> false
    end
  end

  defp show_security_dialog(settings) do
    case Application.get_env(:claude_code, :security_dialog_fn) do
      f when is_function(f, 1) ->
        case f.(settings) do
          :approved ->
            Analytics.log_event("tengu_managed_settings_security_dialog_accepted", %{})
            :approved

          :rejected ->
            Analytics.log_event("tengu_managed_settings_security_dialog_rejected", %{})
            :rejected

          other ->
            other
        end

      _ ->
        # No dialog registered — default to accepting in headless mode
        :no_check_needed
    end
  end
end
