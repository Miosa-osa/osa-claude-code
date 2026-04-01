defmodule ClaudeCode.Utils.Model.ModelSupportOverrides do
  @moduledoc """
  Third-party model capability overrides from environment variables.

  Ported from: src/utils/model/modelSupportOverrides.ts

  When a third-party provider (Bedrock, Vertex, Foundry) pins a specific model
  via `ANTHROPIC_DEFAULT_OPUS_MODEL` / `ANTHROPIC_DEFAULT_SONNET_MODEL` /
  `ANTHROPIC_DEFAULT_HAIKU_MODEL`, the corresponding capabilities env var
  (`ANTHROPIC_DEFAULT_OPUS_MODEL_SUPPORTED_CAPABILITIES`, etc.) may list which
  extended capabilities that model supports.

  `get_3p_model_capability_override/2` returns:
  - `true` — the capability is listed
  - `false` — the env var is present but the capability is absent
  - `nil` — not applicable (first-party provider, or env var not set)

  Results are cached in an ETS table to mirror the `memoize` behaviour in the
  TypeScript source.
  """

  alias ClaudeCode.Utils.Model.Providers

  @type model_capability_override ::
          :effort
          | :max_effort
          | :thinking
          | :adaptive_thinking
          | :interleaved_thinking

  @ets_table :claude_model_support_overrides_cache

  @tiers [
    %{
      model_env_var: "ANTHROPIC_DEFAULT_OPUS_MODEL",
      capabilities_env_var: "ANTHROPIC_DEFAULT_OPUS_MODEL_SUPPORTED_CAPABILITIES"
    },
    %{
      model_env_var: "ANTHROPIC_DEFAULT_SONNET_MODEL",
      capabilities_env_var: "ANTHROPIC_DEFAULT_SONNET_MODEL_SUPPORTED_CAPABILITIES"
    },
    %{
      model_env_var: "ANTHROPIC_DEFAULT_HAIKU_MODEL",
      capabilities_env_var: "ANTHROPIC_DEFAULT_HAIKU_MODEL_SUPPORTED_CAPABILITIES"
    }
  ]

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Check whether a third-party model capability override is set for `model`.

  Matches `model` against each `ANTHROPIC_DEFAULT_*_MODEL` env var.  When a
  match is found, parses the corresponding `*_SUPPORTED_CAPABILITIES` env var
  and returns `true` / `false` depending on whether `capability` is listed.

  Returns `nil` when on the first-party provider, or when no matching pinned
  model is found.

  Results are memoised by `"{model}:{capability}"` key.
  """
  @spec get_3p_model_capability_override(String.t(), model_capability_override()) ::
          boolean() | nil
  def get_3p_model_capability_override(model, capability) do
    cache_key = "#{String.downcase(model)}:#{capability}"

    ensure_table()

    case :ets.lookup(@ets_table, cache_key) do
      [{_, result}] ->
        result

      [] ->
        result = compute_override(model, capability)
        :ets.insert(@ets_table, {cache_key, result})
        result
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp compute_override(model, capability) do
    if Providers.get_api_provider() == :first_party do
      nil
    else
      m = String.downcase(model)

      Enum.find_value(@tiers, nil, fn tier ->
        pinned = System.get_env(tier.model_env_var)
        capabilities = System.get_env(tier.capabilities_env_var)

        if is_nil(pinned) || is_nil(capabilities) do
          nil
        else
          if m == String.downcase(pinned) do
            capability_atom = to_string(capability)

            result =
              capabilities
              |> String.downcase()
              |> String.split(",")
              |> Enum.map(&String.trim/1)
              |> Enum.member?(capability_atom)

            # Return a tagged tuple so `find_value` can distinguish `false` from `nil`
            {:found, result}
          else
            nil
          end
        end
      end)
      |> case do
        {:found, result} -> result
        nil -> nil
      end
    end
  end

  @doc "Clear the memoisation cache. Used in tests."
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
