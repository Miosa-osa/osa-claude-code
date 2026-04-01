defmodule ClaudeCode.Bridge.Enabled do
  @moduledoc """
  Runtime checks for bridge/Remote Control entitlement.

  Ported from: src/bridge/bridgeEnabled.ts

  Provides guards for whether the bridge is available, whether the env-less
  (v2) path is active, the CSE shim, min-version checks, CCR auto-connect,
  and CCR mirror mode.

  All gate checks call into `ClaudeCode.GrowthBook` for feature flags.
  `ClaudeCode.Auth` is used for subscriber/scope checks. All functions
  degrade gracefully when auth state is not yet loaded (return `false`).
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Subscriber / scope helpers (safe wrappers around auth module)
  # ---------------------------------------------------------------------------

  defp claude_ai_subscriber? do
    try do
      ClaudeCode.Auth.claude_ai_subscriber?()
    rescue
      _ -> false
    end
  end

  defp has_profile_scope? do
    try do
      ClaudeCode.Auth.has_profile_scope?()
    rescue
      _ -> false
    end
  end

  defp oauth_account_info do
    try do
      ClaudeCode.Auth.oauth_account_info()
    rescue
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Runtime check for bridge mode entitlement (cached, non-blocking).

  Returns `true` only when:
  1. The current user is a claude.ai subscriber, AND
  2. The `tengu_ccr_bridge` GrowthBook gate is on.

  Does NOT block on GrowthBook init. Use `bridge_enabled_blocking/0` at
  entitlement gates where a stale `false` would unfairly block access.
  """
  @spec bridge_enabled?() :: boolean()
  def bridge_enabled? do
    bridge_mode_enabled?() and
      claude_ai_subscriber?() and
      ClaudeCode.GrowthBook.get_feature_value("tengu_ccr_bridge", false)
  end

  @doc """
  Blocking entitlement check for Remote Control.

  Returns cached `true` immediately (fast path). If the disk cache says
  `false` or is missing, awaits GrowthBook init and fetches the fresh
  server value (slow path, max ~5 s), then writes it to disk.
  """
  @spec bridge_enabled_blocking() :: boolean()
  def bridge_enabled_blocking do
    bridge_mode_enabled?() and
      claude_ai_subscriber?() and
      ClaudeCode.GrowthBook.check_gate_cached_or_blocking("tengu_ccr_bridge")
  end

  @doc """
  Return a human-readable reason why Remote Control is unavailable, or
  `nil` if it is enabled.
  """
  @spec bridge_disabled_reason() :: String.t() | nil
  def bridge_disabled_reason do
    if bridge_mode_enabled?() do
      cond do
        not claude_ai_subscriber?() ->
          "Remote Control requires a claude.ai subscription. Run `claude auth login` to sign in with your claude.ai account."

        not has_profile_scope?() ->
          "Remote Control requires a full-scope login token. Long-lived tokens (from `claude setup-token` or CLAUDE_CODE_OAUTH_TOKEN) are limited to inference-only for security reasons. Run `claude auth login` to use Remote Control."

        is_nil(oauth_account_info()[:organization_uuid]) ->
          "Unable to determine your organization for Remote Control eligibility. Run `claude auth login` to refresh your account information."

        not ClaudeCode.GrowthBook.check_gate_cached_or_blocking("tengu_ccr_bridge") ->
          "Remote Control is not yet enabled for your account."

        true ->
          nil
      end
    else
      "Remote Control is not available in this build."
    end
  end

  @doc """
  Runtime check for the env-less (v2) REPL bridge path.

  Returns `true` when `tengu_bridge_repl_v2` is enabled.
  """
  @spec env_less_bridge_enabled?() :: boolean()
  def env_less_bridge_enabled? do
    bridge_mode_enabled?() and
      ClaudeCode.GrowthBook.get_feature_value("tengu_bridge_repl_v2", false)
  end

  @doc """
  Kill-switch for the `cse_*` → `session_*` client-side retag shim.

  Defaults to `true` (shim active) until explicitly disabled via
  `tengu_bridge_repl_v2_cse_shim_enabled`.
  """
  @spec cse_shim_enabled?() :: boolean()
  def cse_shim_enabled? do
    bridge_mode_enabled?() and
      ClaudeCode.GrowthBook.get_feature_value(
        "tengu_bridge_repl_v2_cse_shim_enabled",
        true
      )
  end

  @doc """
  Returns an error message if the current CLI version is below the minimum
  required for the v1 (env-based) Remote Control path, or `nil` if fine.

  Uses cached (non-blocking) GrowthBook config. If GrowthBook hasn't loaded
  yet, the default `'0.0.0'` means the check passes.
  """
  @spec check_bridge_min_version(String.t()) :: String.t() | nil
  def check_bridge_min_version(current_version) do
    if bridge_mode_enabled?() do
      config =
        ClaudeCode.GrowthBook.get_dynamic_config(
          "tengu_bridge_min_version",
          %{"minVersion" => "0.0.0"}
        )

      min_version = config["minVersion"] || "0.0.0"

      if min_version != "0.0.0" and
           ClaudeCode.Semver.lt?(current_version, min_version) do
        "Your version of Claude Code (#{current_version}) is too old for Remote Control.\n" <>
          "Version #{min_version} or higher is required. Run `claude update` to update."
      end
    end
  end

  @doc """
  Default for `remote_control_at_startup` when the user hasn't set it.

  When `CCR_AUTO_CONNECT` build flag is present (ant-only) and the
  `tengu_cobalt_harbor` GrowthBook gate is on, all sessions connect to CCR
  by default. The user can still opt out by setting
  `remoteControlAtStartup=false` in config.
  """
  @spec ccr_auto_connect_default() :: boolean()
  def ccr_auto_connect_default do
    System.get_env("CCR_AUTO_CONNECT") == "1" and
      ClaudeCode.GrowthBook.get_feature_value("tengu_cobalt_harbor", false)
  end

  @doc """
  Opt-in CCR mirror mode — every local session spawns an outbound-only
  Remote Control session. Separate from `ccr_auto_connect_default/0`.
  """
  @spec ccr_mirror_enabled?() :: boolean()
  def ccr_mirror_enabled? do
    System.get_env("CCR_MIRROR") == "1" and
      (env_truthy?("CLAUDE_CODE_CCR_MIRROR") or
         ClaudeCode.GrowthBook.get_feature_value("tengu_ccr_mirror", false))
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Whether bridge mode is enabled at the build/config level.
  # In Elixir this is driven by an application env rather than a bun:bundle macro.
  defp bridge_mode_enabled? do
    Application.get_env(:claude_code, :bridge_mode, false)
  end

  defp env_truthy?(name) do
    val = System.get_env(name, "")
    val not in ["", "0", "false", "no"]
  end
end
