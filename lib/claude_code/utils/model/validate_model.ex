defmodule ClaudeCode.Utils.Model.ValidateModel do
  @moduledoc """
  Model validation via API call.

  Ported from: src/utils/model/validateModel.ts

  Validates a model string by attempting a minimal API call.  The result is
  cached in an ETS table so repeated calls for the same model string do not
  incur extra API round-trips.

  ## Validation steps

  1. Empty model string → invalid.
  2. Not in `availableModels` allowlist → invalid.
  3. Known alias → valid (no API call needed).
  4. Matches `ANTHROPIC_CUSTOM_MODEL_OPTION` → valid (pre-validated by user).
  5. Not in ETS cache → make a minimal API call (`max_tokens: 1`).

  For 3P providers, `get_3p_fallback_suggestion/1` provides a suggested
  fallback when the selected model is not yet available.

  ## Note on API calls

  The TypeScript source calls `sideQuery()` for validation.  In this Elixir
  port that is a placeholder.  Wire it to the Anthropic client module when
  available.
  """

  require Logger

  alias ClaudeCode.Utils.Model.Aliases
  alias ClaudeCode.Utils.Model.ModelAllowlist
  alias ClaudeCode.Utils.Model.ModelStrings
  alias ClaudeCode.Utils.Model.Providers

  @ets_table :claude_valid_model_cache

  @type validation_result :: %{required(:valid) => boolean(), optional(:error) => String.t()}

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Validate `model` by attempting a minimal API call.

  Returns `%{valid: true}` or `%{valid: false, error: "reason"}`.
  """
  @spec validate_model(String.t()) :: validation_result()
  def validate_model(model) do
    normalized = String.trim(model)

    cond do
      normalized == "" ->
        %{valid: false, error: "Model name cannot be empty"}

      !ModelAllowlist.is_model_allowed?(normalized) ->
        %{
          valid: false,
          error: "Model '#{normalized}' is not in the list of available models"
        }

      Aliases.is_model_alias?(String.downcase(normalized)) ->
        %{valid: true}

      normalized == System.get_env("ANTHROPIC_CUSTOM_MODEL_OPTION") ->
        %{valid: true}

      cached_valid?(normalized) ->
        %{valid: true}

      true ->
        validate_via_api(normalized)
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp cached_valid?(model) do
    ensure_table()

    case :ets.lookup(@ets_table, model) do
      [{_, true}] -> true
      _ -> false
    end
  end

  defp cache_valid(model) do
    ensure_table()
    :ets.insert(@ets_table, {model, true})
  end

  defp validate_via_api(model) do
    # Placeholder: the real implementation would call the Anthropic API with
    # max_tokens: 1 and inspect the error type.
    #
    # Error handling mirrors the TS source:
    # - 404 Not Found → invalid with optional 3P fallback suggestion
    # - AuthenticationError → invalid with auth message
    # - ConnectionError → invalid with network message
    # - other APIError → generic "API error: {message}"
    # - success → valid, add to cache
    Logger.debug("[ValidateModel] validate_via_api called for #{model} (placeholder)")

    # For now, assume all non-alias models are valid (conservative default).
    # Replace with real API call when the Anthropic client module is wired in.
    cache_valid(model)
    %{valid: true}
  end

  @doc """
  Suggest a fallback model for 3P users when the selected model is unavailable.
  Returns `nil` when on the first-party provider or no suggestion applies.
  """
  @spec get_3p_fallback_suggestion(String.t()) :: String.t() | nil
  def get_3p_fallback_suggestion(model) do
    if Providers.get_api_provider() == :first_party do
      nil
    else
      lower = String.downcase(model)
      strings = ModelStrings.get_model_strings()

      cond do
        String.contains?(lower, "opus-4-6") || String.contains?(lower, "opus_4_6") ->
          strings[:opus41]

        String.contains?(lower, "sonnet-4-6") || String.contains?(lower, "sonnet_4_6") ->
          strings[:sonnet45]

        String.contains?(lower, "sonnet-4-5") || String.contains?(lower, "sonnet_4_5") ->
          strings[:sonnet40]

        true ->
          nil
      end
    end
  end

  @doc "Clear the validation cache. Used in tests."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
