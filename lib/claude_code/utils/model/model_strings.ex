defmodule ClaudeCode.Utils.Model.ModelStrings do
  @moduledoc """
  Runtime model string resolution.

  Ported from: src/utils/model/modelStrings.ts

  ## Responsibilities

  - Build the provider-specific model string map from `Configs` and any
    user-configured `modelOverrides` from settings.
  - Expose `get_model_strings/0` as the single entry point for other modules.
  - Resolve overridden model IDs back to their canonical first-party IDs (e.g.
    a Bedrock ARN → `"claude-opus-4-6"`).

  ## Bedrock inference profiles

  On Bedrock, model strings may be overridden with cross-region inference
  profile IDs fetched via the Bedrock API.  The fetch is asynchronous and the
  built-in defaults are used until it completes.

  In this Elixir port the Bedrock profile fetch is a placeholder Task that can
  be wired to the real AWS SDK integration.  The ETS cache stores the result
  once available.
  """

  require Logger

  alias ClaudeCode.Utils.Model.Configs
  alias ClaudeCode.Utils.Model.Providers

  @ets_table :claude_model_strings_cache

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return the current model string map for the active provider.

  Applies any user-configured `modelOverrides` from settings on top of the
  provider defaults.  For Bedrock users, the Bedrock inference profile fetch
  runs in the background; built-in defaults are returned until it completes.
  """
  @spec get_model_strings() :: %{Configs.model_key() => String.t()}
  def get_model_strings do
    case get_cached_model_strings() do
      nil ->
        init_model_strings()
        apply_model_overrides(Configs.get_builtin_model_strings(Providers.get_api_provider()))

      cached ->
        apply_model_overrides(cached)
    end
  end

  @doc """
  Ensure model strings are fully initialised.

  For Bedrock users this waits for the inference profile fetch to complete.
  Safe to call multiple times.
  """
  @spec ensure_model_strings_initialized() :: :ok
  def ensure_model_strings_initialized do
    case get_cached_model_strings() do
      nil ->
        if Providers.get_api_provider() != :bedrock do
          provider = Providers.get_api_provider()
          set_cached_model_strings(Configs.get_builtin_model_strings(provider))
        else
          # Trigger Bedrock profile fetch and wait for completion
          fetch_bedrock_model_strings()
        end

      _ ->
        :ok
    end
  end

  @doc """
  Resolve an overridden model ID (e.g. a Bedrock ARN) back to the canonical
  first-party model ID.

  Returns the input unchanged if no override matches.
  Safe to call before settings are loaded.
  """
  @spec resolve_overridden_model(String.t()) :: String.t()
  def resolve_overridden_model(model_id) do
    overrides = get_model_overrides()

    if is_nil(overrides) do
      model_id
    else
      case Enum.find(overrides, fn {_canonical, override} -> override == model_id end) do
        {canonical, _} -> canonical
        nil -> model_id
      end
    end
  rescue
    _ -> model_id
  end

  @doc "Reset the model strings cache. Used in tests."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@ets_table)
    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp init_model_strings do
    provider = Providers.get_api_provider()

    if provider != :bedrock do
      set_cached_model_strings(Configs.get_builtin_model_strings(provider))
    else
      # Fire Bedrock profile fetch in background; don't block the caller.
      Task.start(fn -> fetch_bedrock_model_strings() end)
    end
  end

  defp fetch_bedrock_model_strings do
    # Placeholder for Bedrock inference profile fetch.
    # When the AWS Bedrock SDK is integrated, this function should:
    # 1. Call ListInferenceProfiles to get system-defined profiles
    # 2. Match each canonical model ID against the profile list
    # 3. Call set_cached_model_strings/1 with the result
    #
    # For now, use built-in Bedrock model strings as defaults.
    Logger.debug("[ModelStrings] Using built-in Bedrock defaults (profile fetch not implemented)")
    set_cached_model_strings(Configs.get_builtin_model_strings(:bedrock))
    :ok
  end

  defp apply_model_overrides(model_strings) do
    overrides = get_model_overrides()

    if is_nil(overrides) || map_size(overrides) == 0 do
      model_strings
    else
      canonical_to_key = Configs.canonical_id_to_key()

      Enum.reduce(overrides, model_strings, fn {canonical_id, override}, acc ->
        case Map.get(canonical_to_key, canonical_id) do
          nil -> acc
          key -> Map.put(acc, key, override)
        end
      end)
    end
  end

  defp get_model_overrides do
    # Read from application config (populated by settings loader)
    Application.get_env(:claude_code, :model_overrides)
  end

  defp get_cached_model_strings do
    ensure_table()

    case :ets.lookup(@ets_table, :model_strings) do
      [{_, strings}] -> strings
      [] -> nil
    end
  end

  defp set_cached_model_strings(strings) do
    ensure_table()
    :ets.insert(@ets_table, {:model_strings, strings})
    :ok
  end

  defp ensure_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end
end
