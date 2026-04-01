defmodule ClaudeCode.Utils.Model.ContextWindowUpgradeCheck do
  @moduledoc """
  Context-window upgrade hints.

  Ported from: src/utils/model/contextWindowUpgradeCheck.ts

  When a user is on `"opus"` or `"sonnet"` and has access to the 1M-context
  variant, `get_upgrade_message/1` returns a short hint string to show them
  how to unlock more context.
  """

  alias ClaudeCode.Utils.Model.Check1mAccess
  alias ClaudeCode.Utils.Model.Model

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return an upgrade message for the given context, or `nil` if no upgrade is
  available.

  - `:warning` — returns a short `/model` command string (e.g., `"/model opus[1m]"`)
  - `:tip` — returns a human-readable tip message
  """
  @spec get_upgrade_message(:warning | :tip) :: String.t() | nil
  def get_upgrade_message(context) do
    case get_available_upgrade() do
      nil ->
        nil

      upgrade ->
        case context do
          :warning ->
            "/model #{upgrade.alias}"

          :tip ->
            "Tip: You have access to #{upgrade.name} with #{upgrade.multiplier}x more context"

          _ ->
            nil
        end
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp get_available_upgrade do
    current = Model.get_user_specified_model_setting()

    cond do
      current == "opus" && Check1mAccess.check_opus_1m_access?() ->
        %{alias: "opus[1m]", name: "Opus 1M", multiplier: 5}

      current == "sonnet" && Check1mAccess.check_sonnet_1m_access?() ->
        %{alias: "sonnet[1m]", name: "Sonnet 1M", multiplier: 5}

      true ->
        nil
    end
  end
end
