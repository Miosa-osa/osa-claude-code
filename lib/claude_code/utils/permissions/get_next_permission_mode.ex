defmodule ClaudeCode.Utils.Permissions.GetNextPermissionMode do
  @moduledoc """
  Permission-mode cycling logic for the Shift+Tab shortcut.

  Ported from: src/utils/permissions/getNextPermissionMode.ts

  When the user presses Shift+Tab in the TUI the permission mode cycles through
  the available modes.  The order depends on:

  - Whether `bypass_permissions` mode is available for this session
    (`is_bypass_permissions_mode_available?`)
  - Whether auto-mode is available (`is_auto_mode_available?`)
  - The current mode

  ## Cycle order (external builds)

  ```
  default → accept_edits → plan → [bypass_permissions] → [auto] → default
  ```

  Auto and bypass_permissions are only included when the corresponding
  availability flags are set.

  ## Context requirements

  `get_next_permission_mode/1` expects a context map with at least:

  - `:mode` — the current `PermissionMode`
  - `:is_bypass_permissions_mode_available?` — boolean
  - `:is_auto_mode_available?` — boolean (optional, defaults to false)
  """

  alias ClaudeCode.Utils.Permissions.PermissionMode

  @doc """
  Returns the next permission mode when cycling with Shift+Tab.
  """
  @spec get_next_permission_mode(map()) :: PermissionMode.permission_mode()
  def get_next_permission_mode(context) do
    mode = context.mode
    bypass_available = Map.get(context, :is_bypass_permissions_mode_available?, false)
    auto_available_raw = Map.get(context, :is_auto_mode_available?, false)
    auto_available = auto_available_raw and can_cycle_to_auto?(auto_available_raw)

    case mode do
      :default ->
        :accept_edits

      :accept_edits ->
        :plan

      :plan ->
        cond do
          bypass_available -> :bypass_permissions
          auto_available -> :auto
          true -> :default
        end

      :bypass_permissions ->
        if auto_available, do: :auto, else: :default

      :dont_ask ->
        :default

      _ ->
        # :auto and any future modes fall back to :default
        :default
    end
  end

  @doc """
  Computes the next permission mode and returns both the next mode and an
  updated context, applying any necessary cleanup (e.g. stripping dangerous
  permissions on auto-mode entry).
  """
  @spec cycle_permission_mode(map()) :: %{next_mode: atom(), context: map()}
  def cycle_permission_mode(context) do
    next_mode = get_next_permission_mode(context)

    # Apply any context transformations needed for the new mode
    updated_context = transition_permission_mode(context.mode, next_mode, context)

    %{next_mode: next_mode, context: updated_context}
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec can_cycle_to_auto?(boolean()) :: boolean()
  defp can_cycle_to_auto?(auto_available) do
    # In external builds auto-mode is never available
    auto_available
  end

  @spec transition_permission_mode(atom(), atom(), map()) :: map()
  defp transition_permission_mode(_from, to, context) do
    # Delegate to permissionSetup logic; in external builds just set the mode
    ClaudeCode.Utils.Permissions.PermissionSetup.transition_permission_mode(
      context,
      to
    )
  rescue
    _ -> %{context | mode: to}
  end
end
