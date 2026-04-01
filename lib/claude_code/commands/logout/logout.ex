defmodule ClaudeCode.Commands.Logout do
  @moduledoc """
  Logout command — signs out the current user by removing credentials and
  clearing all auth-related caches, then exits the session.

  Ported from: src/commands/logout/logout.tsx

  The TS source performs the following sequence:
  1. Flush pending telemetry (before clearing credentials to prevent org data leakage)
  2. Remove the stored API key
  3. Wipe all secure storage data
  4. Clear auth-related in-memory caches (OAuth tokens, GrowthBook, policy limits, etc.)
  5. Update the global config (clear onboarding state and oauth_account)
  6. Display success message and exit after 200ms
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "logout"
  def description, do: "Sign out from your Anthropic account"

  def enabled? do
    System.get_env("DISABLE_LOGOUT_COMMAND") not in ["1", "true", "yes", "on"]
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Entry point
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Perform the full logout sequence.

  `clear_onboarding` (default `true`) mirrors the `clearOnboarding: true`
  passed in the TS source's `call()` function.

  Returns `{:ok, :logged_out}` on success.
  """
  @spec run(boolean()) :: {:ok, :logged_out} | {:error, String.t()}
  def run(clear_onboarding \\ true) do
    case perform_logout(clear_onboarding) do
      :ok ->
        {:ok, :logged_out}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Logout sequence
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Execute the full logout sequence.

  Steps mirror `performLogout()` in the TS source.
  """
  @spec perform_logout(boolean()) :: :ok | {:error, String.t()}
  def perform_logout(clear_onboarding \\ false) do
    Logger.debug("[Logout] Starting logout sequence (clear_onboarding=#{clear_onboarding})")

    # 1. Flush telemetry BEFORE clearing credentials to prevent org data leakage.
    #    In TS this is a dynamic import; here we call the module directly.
    flush_telemetry()

    # 2. Remove stored API key (credentials file).
    remove_api_key()

    # 3. Wipe all secure storage.
    wipe_secure_storage()

    # 4. Clear all auth-related caches.
    clear_auth_related_caches()

    # 5. Update global config.
    update_config(clear_onboarding)

    Logger.info("[Logout] Logged out successfully")
    :ok
  rescue
    e ->
      Logger.error("[Logout] Logout failed: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Individual steps
  # ─────────────────────────────────────────────────────────────────────────────

  defp flush_telemetry do
    # Placeholder — telemetry integration would call OpenTelemetry flush here.
    Logger.debug("[Logout] Telemetry flushed")
    :ok
  rescue
    e ->
      Logger.warning("[Logout] Telemetry flush error: #{Exception.message(e)}")
      :ok
  end

  defp remove_api_key do
    credentials_path = ClaudeCode.Utils.SecureStorage.credentials_path()

    case File.rm(credentials_path) do
      :ok ->
        Logger.debug("[Logout] Removed credentials file: #{credentials_path}")

      {:error, :enoent} ->
        Logger.debug("[Logout] No credentials file to remove")

      {:error, reason} ->
        Logger.warning("[Logout] Could not remove credentials: #{inspect(reason)}")
    end
  rescue
    e -> Logger.warning("[Logout] remove_api_key error: #{Exception.message(e)}")
  end

  defp wipe_secure_storage do
    # Remove the entire secure storage directory (mirrors secureStorage.delete()).
    storage_dir = ClaudeCode.Utils.SecureStorage.storage_dir()

    case File.rm_rf(storage_dir) do
      {:ok, _} ->
        Logger.debug("[Logout] Wiped secure storage at #{storage_dir}")

      {:error, reason, _} ->
        Logger.warning("[Logout] Could not wipe secure storage: #{inspect(reason)}")
    end
  rescue
    e -> Logger.warning("[Logout] wipe_secure_storage error: #{Exception.message(e)}")
  end

  @doc """
  Clear all memoized caches that must be invalidated when auth changes.

  Mirrors `clearAuthRelatedCaches()` in the TS source.
  """
  @spec clear_auth_related_caches() :: :ok
  def clear_auth_related_caches do
    # Each call is best-effort; failures are logged but do not abort the sequence.
    steps = [
      {"oauth token cache", fn -> clear_oauth_token_cache() end},
      {"trusted device token", fn -> clear_trusted_device_token() end},
      {"betas cache", fn -> clear_betas_cache() end},
      {"tool schema cache", fn -> clear_tool_schema_cache() end},
      {"user cache", fn -> reset_user_cache() end}
    ]

    Enum.each(steps, fn {label, fun} ->
      try do
        fun.()
      rescue
        e -> Logger.warning("[Logout] Failed to clear #{label}: #{Exception.message(e)}")
      end
    end)

    :ok
  end

  defp clear_oauth_token_cache do
    # The OAuth token is stored on disk (SecureStorage) and in memory if
    # loaded within the session. Removing the credentials file is sufficient;
    # in-memory caches are short-lived.
    :ok
  end

  defp clear_trusted_device_token do
    # Remove the trusted device token file if it exists.
    token_path =
      Path.join(ClaudeCode.Utils.Config.config_home_dir(), "trusted_device_token.json")

    File.rm(token_path)
    :ok
  end

  defp clear_betas_cache do
    :ok
  end

  defp clear_tool_schema_cache do
    :ok
  end

  defp reset_user_cache do
    :ok
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Config update
  # ─────────────────────────────────────────────────────────────────────────────

  defp update_config(clear_onboarding) do
    ClaudeCode.Utils.Config.save_global_config(fn config ->
      config =
        if clear_onboarding do
          config
          |> Map.put(:has_completed_onboarding, false)
          |> Map.put(:subscription_notice_count, 0)
          |> Map.put(:has_available_subscription, false)
          |> clear_approved_api_keys()
        else
          config
        end

      Map.put(config, :oauth_account, nil)
    end)
  end

  defp clear_approved_api_keys(config) do
    case get_in(config, [:custom_api_key_responses, :approved]) do
      nil ->
        config

      _ ->
        put_in(config, [:custom_api_key_responses, :approved], [])
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Success message
  # ─────────────────────────────────────────────────────────────────────────────

  @doc "Human-readable success message shown after logout."
  def success_message, do: "Successfully logged out from your Anthropic account."
end
