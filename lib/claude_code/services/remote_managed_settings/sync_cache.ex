defmodule ClaudeCode.Services.RemoteManagedSettings.SyncCache do
  @moduledoc """
  Eligibility check for remote-managed settings.

  The cache state itself lives in `SyncCacheState` (a leaf module with no
  auth imports). This module provides `is_remote_managed_settings_eligible?/0`
  — the one function that needs to inspect authentication context — plus a
  `reset_sync_cache/0` wrapper that clears both the local eligibility mirror
  and the leaf state.

  ## Eligibility rules

  | Condition | Eligible? |
  |-----------|-----------|
  | Third-party API provider | No |
  | Custom (non-first-party) base URL | No |
  | `CLAUDE_CODE_ENTRYPOINT=local-agent` | No |
  | OAuth token with `subscriptionType: nil` | Yes (let API decide) |
  | OAuth token with enterprise or team plan | Yes |
  | API key available | Yes |
  | Anything else | No |

  The result is memoized in an ETS cell. Calling `reset_sync_cache/0` clears
  the memo so the next call re-evaluates.

  Ported from: src/services/remoteManagedSettings/syncCache.ts
  """

  alias ClaudeCode.Services.RemoteManagedSettings.SyncCacheState

  @ets_table :rms_sync_cache_eligibility

  defp ensure_table do
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :public, :set])
      :ets.insert(@ets_table, {:cached, :undefined})
    end

    :ok
  end

  defp get_cached do
    ensure_table()

    case :ets.lookup(@ets_table, :cached) do
      [{:cached, v}] -> v
      [] -> :undefined
    end
  end

  defp set_cached(v) do
    ensure_table()
    :ets.insert(@ets_table, {:cached, v})
    v
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Reset the eligibility memo and the leaf cache state.

  Called when auth state changes (login/logout/credential rotation) so that
  the next eligibility check re-evaluates from scratch.
  """
  @spec reset_sync_cache() :: :ok
  def reset_sync_cache do
    set_cached(:undefined)
    SyncCacheState.reset_sync_cache()
  end

  @doc """
  Return `true` when the current user/configuration is eligible for
  remote-managed settings.

  The result is computed once and cached. Re-evaluates after `reset_sync_cache/0`.
  """
  @spec is_remote_managed_settings_eligible?() :: boolean()
  def is_remote_managed_settings_eligible? do
    case get_cached() do
      :undefined -> compute_and_cache()
      v -> v
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp compute_and_cache do
    result = compute_eligibility()
    set_cached(result)
    SyncCacheState.set_eligibility(result)
    result
  end

  defp compute_eligibility do
    # Third-party providers never hit the settings endpoint
    api_provider = Application.get_env(:claude_code, :api_provider, "firstParty")

    if api_provider != "firstParty" do
      false
    else
      # Custom base URL users should not hit the settings endpoint
      if not is_first_party_base_url?() do
        false
      else
        # local-agent entrypoint (Cowork VMs) is not eligible
        if System.get_env("CLAUDE_CODE_ENTRYPOINT") == "local-agent" do
          false
        else
          check_auth_eligibility()
        end
      end
    end
  end

  defp check_auth_eligibility do
    # Use injected auth check function for testability
    auth_fn = Application.get_env(:claude_code, :get_oauth_tokens_fn)

    tokens =
      if is_function(auth_fn, 0) do
        auth_fn.()
      else
        nil
      end

    cond do
      # Externally-injected tokens without subscriptionType: let the API decide
      tokens && tokens[:access_token] && is_nil(tokens[:subscription_type]) ->
        true

      # OAuth users with enterprise or team plans
      tokens && tokens[:access_token] &&
          tokens[:subscription_type] in ["enterprise", "team"] ->
        true

      # Console (API key) users
      true ->
        api_key_fn = Application.get_env(:claude_code, :get_api_key_fn)

        if is_function(api_key_fn, 0) do
          case api_key_fn.() do
            key when is_binary(key) and byte_size(key) > 0 -> true
            _ -> false
          end
        else
          false
        end
    end
  end

  defp is_first_party_base_url? do
    case Application.get_env(:claude_code, :anthropic_base_url) do
      nil ->
        true

      url when is_binary(url) ->
        String.contains?(url, "anthropic.com") or
          String.contains?(url, "api.claude.ai")

      _ ->
        true
    end
  end
end
