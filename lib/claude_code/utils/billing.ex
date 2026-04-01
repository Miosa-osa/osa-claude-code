defmodule ClaudeCode.Utils.Billing do
  @moduledoc """
  Billing and cost-reporting access checks.

  Ported from: src/utils/billing.ts

  ## Overview

  Determines whether the currently authenticated user has access to billing
  information in the Anthropic console or in the Claude.ai subscriber
  interface.

  ## Key Functions

    * `has_console_billing_access/0` — True when the user is an API user with
      admin or billing org/workspace roles.
    * `has_claude_ai_billing_access/0` — True when the user is a Claude.ai
      subscriber (Max/Pro) or an admin/billing/owner in a Team/Enterprise plan.
    * `set_mock_billing_access_override/1` — Test helper to force a value.
  """

  alias ClaudeCode.Utils.Auth
  alias ClaudeCode.Utils.Config

  # Process-level override for test mocking
  @mock_key {__MODULE__, :mock_billing_override}

  @doc """
  Returns true when the signed-in user has access to console billing
  information.

  Rules:
    - `DISABLE_COST_WARNINGS` env var → always false.
    - Claude.ai subscriber → false (no API billing).
    - No authentication → false.
    - Org/workspace role must be `admin`, `billing`, `workspace_admin`, or
      `workspace_billing`.
  """
  @spec has_console_billing_access() :: boolean()
  def has_console_billing_access do
    if truthy_env?("DISABLE_COST_WARNINGS") do
      false
    else
      with false <- Auth.is_claude_ai_subscriber(),
           true <- has_any_authentication(),
           config <- Config.get_global_config(),
           org_role when not is_nil(org_role) <- get_in(config, [:oauth_account, :organization_role]),
           ws_role when not is_nil(ws_role) <- get_in(config, [:oauth_account, :workspace_role]) do
        org_role in ["admin", "billing"] or ws_role in ["workspace_admin", "workspace_billing"]
      else
        _ -> false
      end
    end
  end

  @doc """
  Returns true when the user has billing access through their Claude.ai
  subscription.

  Respects the mock override set by `set_mock_billing_access_override/1`.

  Rules:
    - Mock override if set.
    - Must be a Claude.ai subscriber.
    - Max/Pro subscribers → always true.
    - Team/Enterprise → must have admin, billing, owner, or primary_owner org role.
  """
  @spec has_claude_ai_billing_access() :: boolean()
  def has_claude_ai_billing_access do
    case :persistent_term.get(@mock_key, :unset) do
      :unset -> check_claude_ai_billing_access()
      nil -> check_claude_ai_billing_access()
      override -> override
    end
  end

  @doc """
  Overrides the result of `has_claude_ai_billing_access/0` for testing.

  Pass `nil` to clear the override.
  """
  @spec set_mock_billing_access_override(boolean() | nil) :: :ok
  def set_mock_billing_access_override(nil) do
    try do
      :persistent_term.erase(@mock_key)
    rescue
      _ -> :ok
    end

    :ok
  end

  def set_mock_billing_access_override(value) when is_boolean(value) do
    :persistent_term.put(@mock_key, value)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec check_claude_ai_billing_access() :: boolean()
  defp check_claude_ai_billing_access do
    if not Auth.is_claude_ai_subscriber() do
      false
    else
      subscription_type = Auth.get_subscription_type()

      if subscription_type in [:max, :pro, "max", "pro"] do
        true
      else
        config = Config.get_global_config()
        org_role = get_in(config, [:oauth_account, :organization_role])

        is_binary(org_role) and
          org_role in ["admin", "billing", "owner", "primary_owner"]
      end
    end
  end

  @spec has_any_authentication() :: boolean()
  defp has_any_authentication do
    auth_source = Auth.get_auth_token_source()
    api_key = Auth.get_anthropic_api_key()

    Map.get(auth_source, :has_token, false) or not is_nil(api_key)
  end

  @spec truthy_env?(String.t()) :: boolean()
  defp truthy_env?(key) do
    case System.get_env(key) do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      _ -> true
    end
  end
end
