defmodule ClaudeCode.Commands.Advisor do
  @moduledoc """
  Advisor model configuration command — allows users to configure a secondary
  "advisor" model that provides guidance to the main model.

  Ported from: src/commands/advisor.ts

  The command is only enabled when the `canUserConfigureAdvisor()` check
  passes. In the TS source this check is gated on a feature flag and user
  type. Here we gate it on the `CLAUDE_CODE_ADVISOR_ENABLED` environment
  variable or `USER_TYPE=ant`.

  Usage:
    /advisor              — show current advisor setting
    /advisor <model>      — set advisor to <model>
    /advisor off          — disable the advisor
    /advisor unset        — alias for off
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "advisor"
  def description, do: "Configure the advisor model"
  def argument_hint, do: "[<model>|off]"
  def supports_non_interactive?, do: true

  def enabled?, do: can_user_configure_advisor?()
  def hidden?, do: not can_user_configure_advisor?()

  defp can_user_configure_advisor? do
    System.get_env("USER_TYPE") == "ant" or
      System.get_env("CLAUDE_CODE_ADVISOR_ENABLED") in ["1", "true", "yes", "on"]
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @type advisor_state :: %{
          advisor_model: String.t() | nil,
          main_loop_model: String.t()
        }

  @type command_result :: {:ok, String.t()} | {:error, String.t()}

  @doc """
  Handle the `/advisor` command.

  `args`  — raw argument string from the slash command.
  `state` — map with `:advisor_model` and `:main_loop_model`.

  Returns `{:ok, message}` or `{:error, message}` plus the updated state
  as `{result, new_state}`.
  """
  @spec run(String.t(), advisor_state()) ::
          {{:ok, String.t()} | {:error, String.t()}, advisor_state()}
  def run(args, state) do
    arg = args |> String.trim() |> String.downcase()
    base_model = state.main_loop_model

    cond do
      # /advisor with no args — show current setting
      arg == "" ->
        handle_show(state, base_model)

      # /advisor unset or /advisor off — disable
      arg in ["unset", "off"] ->
        handle_unset(state)

      # /advisor <model> — set
      true ->
        handle_set(arg, state, base_model)
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Show
  # ─────────────────────────────────────────────────────────────────────────────

  defp handle_show(%{advisor_model: nil} = state, _base_model) do
    msg = "Advisor: not set\nUse \"/advisor <model>\" to enable (e.g. \"/advisor opus\")."
    {{:ok, msg}, state}
  end

  defp handle_show(%{advisor_model: current} = state, base_model) do
    if model_supports_advisor?(base_model) do
      msg =
        "Advisor: #{current}\nUse \"/advisor unset\" to disable or \"/advisor <model>\" to change."

      {{:ok, msg}, state}
    else
      msg =
        "Advisor: #{current} (inactive)\n" <>
          "The current model (#{base_model}) does not support advisors."

      {{:ok, msg}, state}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Unset
  # ─────────────────────────────────────────────────────────────────────────────

  defp handle_unset(%{advisor_model: nil} = state) do
    {{:ok, "Advisor already unset."}, state}
  end

  defp handle_unset(%{advisor_model: prev} = state) do
    new_state = Map.put(state, :advisor_model, nil)
    persist_advisor(nil)
    {{:ok, "Advisor disabled (was #{prev})."}, new_state}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Set
  # ─────────────────────────────────────────────────────────────────────────────

  defp handle_set(model_arg, state, base_model) do
    normalized = normalize_model_string(model_arg)

    cond do
      not valid_advisor_model?(normalized) ->
        msg = "The model #{model_arg} (#{normalized}) cannot be used as an advisor"
        {{:error, msg}, state}

      true ->
        new_state = Map.put(state, :advisor_model, normalized)
        persist_advisor(normalized)

        msg =
          if model_supports_advisor?(base_model) do
            "Advisor set to #{normalized}."
          else
            "Advisor set to #{normalized}.\n" <>
              "Note: Your current model (#{base_model}) does not support advisors. " <>
              "Switch to a supported model to use the advisor."
          end

        {{:ok, msg}, new_state}
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Model helpers
  # ─────────────────────────────────────────────────────────────────────────────

  # Models that can serve as advisors (must support extended thinking / guidance).
  @advisor_capable_models ~w[
    claude-opus-4
    claude-opus-4-5
    claude-opus-3-5
    claude-sonnet-4-5
  ]

  # Main-loop models that support the advisor protocol.
  @advisor_supported_main_models ~w[
    claude-sonnet-4-5
    claude-sonnet-4
  ]

  defp valid_advisor_model?(model) do
    Enum.any?(@advisor_capable_models, &String.starts_with?(model, &1))
  end

  defp model_supports_advisor?(base_model) do
    Enum.any?(@advisor_supported_main_models, &String.starts_with?(base_model, &1))
  end

  defp normalize_model_string(arg) do
    # Expand shorthand (e.g. "opus" → "claude-opus-4-5")
    case arg do
      "opus" -> "claude-opus-4-5"
      "sonnet" -> "claude-sonnet-4-5"
      "haiku" -> "claude-haiku-3-5"
      other -> other
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Persistence
  # ─────────────────────────────────────────────────────────────────────────────

  defp persist_advisor(model) do
    ClaudeCode.Utils.Config.save_global_config(fn config ->
      Map.put(config, :advisor_model, model)
    end)
  rescue
    e -> Logger.warning("[Advisor] Failed to persist advisor setting: #{Exception.message(e)}")
  end
end
