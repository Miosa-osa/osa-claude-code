defmodule ClaudeCode.Utils.Model.Providers do
  @moduledoc """
  API provider detection and utilities.

  Ported from: src/utils/model/providers.ts

  ## Providers

  - `:first_party` — direct Anthropic API (default)
  - `:bedrock` — AWS Bedrock
  - `:vertex` — Google Vertex AI
  - `:foundry` — Azure AI Foundry

  Provider is determined by environment variables at runtime.
  """

  @type api_provider :: :first_party | :bedrock | :vertex | :foundry

  @doc """
  Return the active API provider based on environment variables.

  Priority: Bedrock > Vertex > Foundry > first_party.
  """
  @spec get_api_provider() :: api_provider()
  def get_api_provider do
    cond do
      env_truthy?("CLAUDE_CODE_USE_BEDROCK") -> :bedrock
      env_truthy?("CLAUDE_CODE_USE_VERTEX") -> :vertex
      env_truthy?("CLAUDE_CODE_USE_FOUNDRY") -> :foundry
      true -> :first_party
    end
  end

  @doc """
  Check whether `ANTHROPIC_BASE_URL` points to a first-party Anthropic API URL.

  Returns true if the env var is unset (uses the default endpoint) or if it
  points to `api.anthropic.com` (or `api-staging.anthropic.com` for Ant users).
  """
  @spec is_first_party_anthropic_base_url?() :: boolean()
  def is_first_party_anthropic_base_url? do
    case System.get_env("ANTHROPIC_BASE_URL") do
      nil ->
        true

      base_url ->
        allowed_hosts =
          if System.get_env("USER_TYPE") == "ant" do
            ["api.anthropic.com", "api-staging.anthropic.com"]
          else
            ["api.anthropic.com"]
          end

        case URI.parse(base_url) do
          %URI{host: host} when is_binary(host) -> host in allowed_hosts
          _ -> false
        end
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp env_truthy?(var) do
    case System.get_env(var) do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      "FALSE" -> false
      _ -> true
    end
  end
end
