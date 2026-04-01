defmodule ClaudeCode.Constants.Keys do
  @moduledoc """
  API / SDK keys used for third-party integrations.

  Ported from: src/constants/keys.ts
  """

  @doc """
  Returns the GrowthBook client key appropriate for the current environment.

  - `ant` users: dev key when `ENABLE_GROWTHBOOK_DEV` is truthy, prod key otherwise.
  - All other users: public SDK key.
  """
  @spec get_growth_book_client_key() :: String.t()
  def get_growth_book_client_key do
    case System.get_env("USER_TYPE") do
      "ant" ->
        if truthy?(System.get_env("ENABLE_GROWTHBOOK_DEV")) do
          "sdk-yZQvlplybuXjYh6L"
        else
          "sdk-xRVcrliHIlrg4og4"
        end

      _ ->
        "sdk-zAZezfDKGoZuXXKe"
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp truthy?(nil), do: false
  defp truthy?(""), do: false
  defp truthy?("0"), do: false
  defp truthy?("false"), do: false
  defp truthy?("no"), do: false
  defp truthy?(_), do: true
end
