defmodule ClaudeCode.Utils.Hooks.HooksConfigSnapshot do
  @moduledoc """
  Snapshot of the initial hooks configuration, captured once at startup.

  Ported from: src/utils/hooks/hooksConfigSnapshot.ts

  ## Policy precedence

  1. If `policySettings.disableAllHooks == true` → return empty map.
  2. If `policySettings.allowManagedHooksOnly == true` → return only
     `policySettings.hooks`.
  3. If plugin-only customization policy is active for "hooks" → return only
     `policySettings.hooks`.
  4. If merged settings have `disableAllHooks == true` → return only managed
     (policySettings) hooks (non-managed settings cannot disable managed hooks).
  5. Otherwise return the full merged hooks from all sources.

  ## `shouldAllowManagedHooksOnly/0`

  Returns `true` when either:
  - `policySettings.allowManagedHooksOnly == true`, or
  - `disableAllHooks` is set in non-managed settings (managed hooks still run).

  ## Snapshot lifecycle

  Call `capture_hooks_config_snapshot/0` once at startup.
  Call `update_hooks_config_snapshot/0` after editing settings via the UI (it
  resets the settings cache first so stale reads don't occur).
  Call `reset_hooks_config_snapshot/0` in tests.
  """

  use Agent

  @name __MODULE__

  # ── Agent start ────────────────────────────────────────────────────────────

  @doc "Starts the snapshot agent."
  @spec start_link(term()) :: Agent.on_start()
  def start_link(_opts) do
    Agent.start_link(fn -> %{config: nil} end, name: @name)
  end

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Checks if only managed (policy-settings) hooks should run.

  Returns `true` when:
  - `policySettings.allowManagedHooksOnly == true`, or
  - `disableAllHooks` is set in non-managed settings (non-managed settings
    cannot disable managed hooks; they become effectively managed-only).
  """
  @spec should_allow_managed_hooks_only?() :: boolean()
  def should_allow_managed_hooks_only? do
    policy = get_settings_for_source(:policy_settings)

    if policy && Map.get(policy, :allow_managed_hooks_only) == true do
      true
    else
      merged = get_merged_settings()

      Map.get(merged, :disable_all_hooks) == true and
        not (policy && Map.get(policy, :disable_all_hooks) == true)
    end
  end

  @doc """
  Returns `true` when managed/policy settings has `disableAllHooks: true`.
  Non-managed `disableAllHooks` does NOT disable managed hooks.
  """
  @spec should_disable_all_hooks_including_managed?() :: boolean()
  def should_disable_all_hooks_including_managed? do
    policy = get_settings_for_source(:policy_settings)
    policy && Map.get(policy, :disable_all_hooks) == true
  end

  @doc """
  Captures a snapshot of the current hooks configuration.
  Should be called once during application startup.
  """
  @spec capture_hooks_config_snapshot() :: :ok
  def capture_hooks_config_snapshot do
    config = get_hooks_from_allowed_sources()

    Agent.update(@name, fn state ->
      %{state | config: config}
    end)

    :ok
  end

  @doc """
  Updates the hooks configuration snapshot.
  Resets the settings cache before reading to ensure freshness.
  """
  @spec update_hooks_config_snapshot() :: :ok
  def update_hooks_config_snapshot do
    reset_settings_cache()
    config = get_hooks_from_allowed_sources()

    Agent.update(@name, fn state ->
      %{state | config: config}
    end)

    :ok
  end

  @doc """
  Returns the current hooks configuration from the snapshot.
  Falls back to capturing a new snapshot if none exists.
  """
  @spec get_hooks_config_from_snapshot() :: map() | nil
  def get_hooks_config_from_snapshot do
    config = Agent.get(@name, & &1.config)

    if is_nil(config) do
      capture_hooks_config_snapshot()
      Agent.get(@name, & &1.config)
    else
      config
    end
  end

  @doc """
  Resets the hooks configuration snapshot (useful for testing).
  Also resets SDK init state to prevent test pollution.
  """
  @spec reset_hooks_config_snapshot() :: :ok
  def reset_hooks_config_snapshot do
    Agent.update(@name, fn _ -> %{config: nil} end)
    reset_sdk_init_state()
    :ok
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec get_hooks_from_allowed_sources() :: map()
  defp get_hooks_from_allowed_sources do
    policy = get_settings_for_source(:policy_settings)

    # If managed settings disables all hooks, return empty
    if policy && Map.get(policy, :disable_all_hooks) == true do
      %{}
    else
      # If allowManagedHooksOnly is set in managed settings, only use managed hooks
      if policy && Map.get(policy, :allow_managed_hooks_only) == true do
        Map.get(policy, :hooks, %{})
      else
        # If plugin-only policy active for hooks, block user/project/local hooks
        if restricted_to_plugin_only?("hooks") do
          Map.get(policy || %{}, :hooks, %{})
        else
          merged = get_merged_settings()

          # If disableAllHooks in non-managed settings, only managed hooks run
          if Map.get(merged, :disable_all_hooks) == true do
            Map.get(policy || %{}, :hooks, %{})
          else
            Map.get(merged, :hooks, %{})
          end
        end
      end
    end
  end

  @spec get_settings_for_source(atom()) :: map() | nil
  defp get_settings_for_source(source) do
    ClaudeCode.Utils.Settings.get_for_source(source)
  rescue
    _ -> nil
  end

  @spec get_merged_settings() :: map()
  defp get_merged_settings do
    ClaudeCode.Utils.Settings.get_merged()
  rescue
    _ -> %{}
  end

  @spec reset_settings_cache() :: :ok
  defp reset_settings_cache do
    ClaudeCode.Utils.Settings.reset_cache()
  rescue
    _ -> :ok
  end

  @spec reset_sdk_init_state() :: :ok
  defp reset_sdk_init_state do
    ClaudeCode.Bootstrap.State.reset_sdk_init_state()
  rescue
    _ -> :ok
  end

  @spec restricted_to_plugin_only?(String.t()) :: boolean()
  defp restricted_to_plugin_only?(feature) do
    ClaudeCode.Utils.Settings.plugin_only_policy?(feature)
  rescue
    _ -> false
  end
end
