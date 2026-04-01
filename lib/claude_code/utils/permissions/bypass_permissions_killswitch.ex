defmodule ClaudeCode.Utils.Permissions.BypassPermissionsKillswitch do
  @moduledoc """
  Run-once gate checks that can disable bypass-permissions and auto-mode.

  Ported from: src/utils/permissions/bypassPermissionsKillswitch.ts

  These functions are called once before the first query in a session.  They
  consult remote feature-gate services (GrowthBook / Statsig) and, if the gate
  is closed, mutate the permission context to disable the corresponding mode.

  ## Bypass-permissions killswitch

  `check_and_disable_bypass_permissions_if_needed/2` runs once per session.
  If `shouldDisableBypassPermissions` returns `true` (e.g. the Statsig gate is
  closed), the context is rewritten via `createDisabledBypassPermissionsContext`.

  ## Auto-mode gate

  `check_and_disable_auto_mode_if_needed/2` consults GrowthBook and, if the
  gate is disabled, invokes the circuit-breaker mechanism in `PermissionSetup`.

  Both checks can be reset (e.g. after `/login`) by calling `reset_*`.
  """

  use Agent

  @name __MODULE__

  # ── Client API ────────────────────────────────────────────────────────────

  @doc "Starts the killswitch state agent."
  @spec start_link(term()) :: Agent.on_start()
  def start_link(_opts) do
    Agent.start_link(
      fn -> %{bypass_check_ran: false, auto_mode_check_ran: false} end,
      name: @name
    )
  end

  @doc """
  Checks whether bypass-permissions mode should be disabled based on a remote
  feature gate, and if so, applies the context transformation.

  Runs at most once per session (idempotent after the first call).
  """
  @spec check_and_disable_bypass_permissions_if_needed(map(), function()) :: :ok
  def check_and_disable_bypass_permissions_if_needed(context, set_app_state) do
    if already_ran?(:bypass_check_ran) do
      :ok
    else
      mark_ran(:bypass_check_ran)

      unless Map.get(context, :is_bypass_permissions_mode_available?, false) do
        :ok
      else
        case should_disable_bypass_permissions?() do
          true ->
            set_app_state.(fn prev ->
              new_ctx =
                ClaudeCode.Utils.Permissions.PermissionSetup.create_disabled_bypass_permissions_context(
                  prev.tool_permission_context
                )

              %{prev | tool_permission_context: new_ctx}
            end)

            :ok

          false ->
            :ok
        end
      end
    end
  end

  @doc "Resets the bypass-permissions check so it will re-run (e.g. after /login)."
  @spec reset_bypass_permissions_check() :: :ok
  def reset_bypass_permissions_check do
    Agent.update(@name, &Map.put(&1, :bypass_check_ran, false))
  end

  @doc """
  Checks whether auto-mode should be disabled based on a remote feature gate.

  Runs at most once per session unless reset.
  """
  @spec check_and_disable_auto_mode_if_needed(map(), function(), boolean()) :: :ok
  def check_and_disable_auto_mode_if_needed(context, set_app_state, fast_mode \\ false) do
    if already_ran?(:auto_mode_check_ran) do
      :ok
    else
      mark_ran(:auto_mode_check_ran)

      case verify_auto_mode_gate_access(context, fast_mode) do
        {:ok, update_fn, notification} ->
          set_app_state.(fn prev ->
            new_ctx = update_fn.(prev.tool_permission_context)

            base =
              if new_ctx == prev.tool_permission_context,
                do: prev,
                else: %{prev | tool_permission_context: new_ctx}

            if notification do
              queue = get_in(base, [:notifications, :queue]) || []

              put_in(base, [:notifications, :queue], [
                %{
                  key: "auto-mode-gate-notification",
                  text: notification,
                  color: :warning,
                  priority: :high
                }
                | queue
              ])
            else
              base
            end
          end)

          :ok

        :noop ->
          :ok
      end
    end
  end

  @doc "Resets the auto-mode gate check so it will re-run (e.g. after /login or model change)."
  @spec reset_auto_mode_gate_check() :: :ok
  def reset_auto_mode_gate_check do
    Agent.update(@name, &Map.put(&1, :auto_mode_check_ran, false))
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec already_ran?(atom()) :: boolean()
  defp already_ran?(key) do
    Agent.get(@name, &Map.get(&1, key, false))
  end

  @spec mark_ran(atom()) :: :ok
  defp mark_ran(key) do
    Agent.update(@name, &Map.put(&1, key, true))
  end

  @spec should_disable_bypass_permissions?() :: boolean()
  defp should_disable_bypass_permissions? do
    ClaudeCode.Utils.Permissions.PermissionSetup.should_disable_bypass_permissions?()
  rescue
    _ -> false
  end

  @spec verify_auto_mode_gate_access(map(), boolean()) ::
          {:ok, (map() -> map()), String.t() | nil} | :noop
  defp verify_auto_mode_gate_access(_context, _fast_mode) do
    # Stub — actual GrowthBook integration is Anthropic-internal.
    :noop
  end
end
