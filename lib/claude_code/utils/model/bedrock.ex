defmodule ClaudeCode.Utils.Model.Bedrock do
  @moduledoc """
  Bedrock-specific model ID helpers and client stubs.

  Ported from: src/utils/model/bedrock.ts

  ## Responsibilities

  - Extract / apply cross-region inference profile prefixes (`"us"`, `"eu"`,
    `"apac"`, `"global"`) from Bedrock model IDs.
  - Extract a model ID from a full Bedrock ARN.
  - Identify foundation model IDs (`"anthropic.*"`).
  - Expose `get_bedrock_inference_profiles/0` as a memoised placeholder for
    the real `ListInferenceProfiles` AWS SDK call.
  - Provide `get_inference_profile_backing_model/1` for cost-calculation
    purposes (placeholder; real SDK integration would go here).

  ## Note on AWS SDK integration

  The TypeScript source imports `@aws-sdk/client-bedrock` dynamically.  In
  this Elixir port, all AWS client functions are placeholders.  Wire them to
  the `ex_aws` / `ex_aws_bedrock` packages when integrating with AWS.
  """

  require Logger

  @bedrock_region_prefixes ["us", "eu", "apac", "global"]
  @type bedrock_region_prefix :: String.t()

  # ETS cache for memoised results
  @ets_table :claude_bedrock_cache

  # ── ARN helpers ────────────────────────────────────────────────────────

  @doc """
  Extract the model/inference-profile ID from a Bedrock ARN.
  Returns the input unchanged if it is not an ARN.

  Supported ARN formats:
  - `arn:aws:bedrock:<region>:<account>:inference-profile/<profile-id>`
  - `arn:aws:bedrock:<region>:<account>:application-inference-profile/<profile-id>`
  - `arn:aws:bedrock:<region>::foundation-model/<model-id>`
  """
  @spec extract_model_id_from_arn(String.t()) :: String.t()
  def extract_model_id_from_arn(model_id) do
    if String.starts_with?(model_id, "arn:") do
      case :binary.match(model_id, "/") do
        :nomatch ->
          model_id

        _ ->
          last_slash = model_id |> String.split("/") |> List.last()
          last_slash || model_id
      end
    else
      model_id
    end
  end

  @doc """
  Return true if `model_id` is a Bedrock foundation model ID
  (i.e., starts with `"anthropic."`).
  """
  @spec is_foundation_model?(String.t()) :: boolean()
  def is_foundation_model?(model_id), do: String.starts_with?(model_id, "anthropic.")

  # ── Region prefix helpers ─────────────────────────────────────────────

  @doc """
  Extract the cross-region inference profile prefix from a Bedrock model ID.

  Returns `"us"`, `"eu"`, `"apac"`, or `"global"` when present, or `nil`
  for foundation models and first-party format IDs.

  Handles ARN format by extracting the profile ID first.

  Examples:
  - `"eu.anthropic.claude-sonnet-4-5-20250929-v1:0"` → `"eu"`
  - `"us.anthropic.claude-opus-4-6-v1"` → `"us"`
  - `"anthropic.claude-3-5-sonnet-20241022-v2:0"` → `nil`
  - `"claude-sonnet-4-5-20250929"` → `nil`
  """
  @spec get_bedrock_region_prefix(String.t()) :: bedrock_region_prefix() | nil
  def get_bedrock_region_prefix(model_id) do
    effective_id = extract_model_id_from_arn(model_id)

    Enum.find(@bedrock_region_prefixes, nil, fn prefix ->
      String.starts_with?(effective_id, "#{prefix}.anthropic.")
    end)
  end

  @doc """
  Apply `prefix` to a Bedrock model ID.

  - If the model already has a region prefix, it is replaced.
  - If the model is a foundation model (`anthropic.*`), the prefix is added.
  - Otherwise the model is returned unchanged.

  Examples:
  - `apply_bedrock_region_prefix("us.anthropic.claude-sonnet-4-5-v1:0", "eu")` →
    `"eu.anthropic.claude-sonnet-4-5-v1:0"`
  - `apply_bedrock_region_prefix("anthropic.claude-3-5-sonnet-v2:0", "eu")` →
    `"eu.anthropic.claude-3-5-sonnet-v2:0"`
  - `apply_bedrock_region_prefix("claude-sonnet-4-5-20250929", "eu")` →
    `"claude-sonnet-4-5-20250929"`
  """
  @spec apply_bedrock_region_prefix(String.t(), bedrock_region_prefix()) :: String.t()
  def apply_bedrock_region_prefix(model_id, prefix) do
    existing = get_bedrock_region_prefix(model_id)

    cond do
      existing ->
        String.replace(model_id, "#{existing}.", "#{prefix}.", global: false)

      is_foundation_model?(model_id) ->
        "#{prefix}.#{model_id}"

      true ->
        model_id
    end
  end

  # ── Inference profile helpers (memoised placeholders) ─────────────────

  @doc """
  Return the list of Anthropic system-defined Bedrock inference profile IDs.

  This is a placeholder for the real `ListInferenceProfiles` AWS SDK call.
  The result is memoised in ETS so it is fetched at most once per process.
  """
  @spec get_bedrock_inference_profiles() :: {:ok, [String.t()]} | {:error, term()}
  def get_bedrock_inference_profiles do
    ensure_table()

    case :ets.lookup(@ets_table, :inference_profiles) do
      [{_, result}] ->
        result

      [] ->
        result = fetch_bedrock_inference_profiles()
        :ets.insert(@ets_table, {:inference_profiles, result})
        result
    end
  end

  defp fetch_bedrock_inference_profiles do
    # Placeholder: real implementation would call:
    #   ExAws.Bedrock.list_inference_profiles(type_equals: "SYSTEM_DEFINED")
    # and filter for Anthropic model profiles.
    Logger.debug(
      "[Bedrock] get_bedrock_inference_profiles/0 called (placeholder — no AWS SDK integration)"
    )

    {:ok, []}
  end

  @doc """
  Return the backing model ID for a given inference profile.

  Used for cost calculation.  This is a placeholder for the real
  `GetInferenceProfile` AWS SDK call.
  """
  @spec get_inference_profile_backing_model(String.t()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def get_inference_profile_backing_model(profile_id) do
    ensure_table()
    cache_key = {:profile_backing, profile_id}

    case :ets.lookup(@ets_table, cache_key) do
      [{_, result}] ->
        result

      [] ->
        result = fetch_profile_backing_model(profile_id)
        :ets.insert(@ets_table, {cache_key, result})
        result
    end
  end

  defp fetch_profile_backing_model(profile_id) do
    Logger.debug(
      "[Bedrock] get_inference_profile_backing_model/1 called for #{profile_id} (placeholder)"
    )

    {:ok, nil}
  end

  # ── Find helpers ──────────────────────────────────────────────────────

  @doc "Return the first profile ID that contains `substring`, or `nil`."
  @spec find_first_match([String.t()], String.t()) :: String.t() | nil
  def find_first_match(profiles, substring) do
    Enum.find(profiles, nil, fn p -> String.contains?(p, substring) end)
  end

  # ── ETS helpers ───────────────────────────────────────────────────────

  @doc "Reset the Bedrock cache. Used in tests."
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
