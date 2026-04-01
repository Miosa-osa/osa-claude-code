defmodule ClaudeCode.Utils.Model.Configs do
  @moduledoc """
  Model configuration maps (provider → model ID string) for every supported
  Claude model.

  Ported from: src/utils/model/configs.ts

  Each model has a map with four provider keys:
  - `:first_party` — direct Anthropic API
  - `:bedrock` — AWS Bedrock
  - `:vertex` — Google Vertex AI
  - `:foundry` — Azure AI Foundry

  `ALL_MODEL_CONFIGS` registers every config under a short key
  (e.g. `:opus46`, `:sonnet45`).  Functions are provided for each config to
  allow pattern-matched access.
  """

  alias ClaudeCode.Utils.Model.Providers

  @type model_config :: %{
          first_party: String.t(),
          bedrock: String.t(),
          vertex: String.t(),
          foundry: String.t()
        }

  @type model_key ::
          :haiku35
          | :haiku45
          | :sonnet35
          | :sonnet37
          | :sonnet40
          | :sonnet45
          | :sonnet46
          | :opus40
          | :opus41
          | :opus45
          | :opus46

  # ── Per-model config maps ───────────────────────────────────────────────

  @claude_3_7_sonnet_config %{
    first_party: "claude-3-7-sonnet-20250219",
    bedrock: "us.anthropic.claude-3-7-sonnet-20250219-v1:0",
    vertex: "claude-3-7-sonnet@20250219",
    foundry: "claude-3-7-sonnet"
  }

  @claude_3_5_v2_sonnet_config %{
    first_party: "claude-3-5-sonnet-20241022",
    bedrock: "anthropic.claude-3-5-sonnet-20241022-v2:0",
    vertex: "claude-3-5-sonnet-v2@20241022",
    foundry: "claude-3-5-sonnet"
  }

  @claude_3_5_haiku_config %{
    first_party: "claude-3-5-haiku-20241022",
    bedrock: "us.anthropic.claude-3-5-haiku-20241022-v1:0",
    vertex: "claude-3-5-haiku@20241022",
    foundry: "claude-3-5-haiku"
  }

  @claude_haiku_4_5_config %{
    first_party: "claude-haiku-4-5-20251001",
    bedrock: "us.anthropic.claude-haiku-4-5-20251001-v1:0",
    vertex: "claude-haiku-4-5@20251001",
    foundry: "claude-haiku-4-5"
  }

  @claude_sonnet_4_config %{
    first_party: "claude-sonnet-4-20250514",
    bedrock: "us.anthropic.claude-sonnet-4-20250514-v1:0",
    vertex: "claude-sonnet-4@20250514",
    foundry: "claude-sonnet-4"
  }

  @claude_sonnet_4_5_config %{
    first_party: "claude-sonnet-4-5-20250929",
    bedrock: "us.anthropic.claude-sonnet-4-5-20250929-v1:0",
    vertex: "claude-sonnet-4-5@20250929",
    foundry: "claude-sonnet-4-5"
  }

  @claude_opus_4_config %{
    first_party: "claude-opus-4-20250514",
    bedrock: "us.anthropic.claude-opus-4-20250514-v1:0",
    vertex: "claude-opus-4@20250514",
    foundry: "claude-opus-4"
  }

  @claude_opus_4_1_config %{
    first_party: "claude-opus-4-1-20250805",
    bedrock: "us.anthropic.claude-opus-4-1-20250805-v1:0",
    vertex: "claude-opus-4-1@20250805",
    foundry: "claude-opus-4-1"
  }

  @claude_opus_4_5_config %{
    first_party: "claude-opus-4-5-20251101",
    bedrock: "us.anthropic.claude-opus-4-5-20251101-v1:0",
    vertex: "claude-opus-4-5@20251101",
    foundry: "claude-opus-4-5"
  }

  @claude_opus_4_6_config %{
    first_party: "claude-opus-4-6",
    bedrock: "us.anthropic.claude-opus-4-6-v1",
    vertex: "claude-opus-4-6",
    foundry: "claude-opus-4-6"
  }

  @claude_sonnet_4_6_config %{
    first_party: "claude-sonnet-4-6",
    bedrock: "us.anthropic.claude-sonnet-4-6",
    vertex: "claude-sonnet-4-6",
    foundry: "claude-sonnet-4-6"
  }

  @all_model_configs %{
    haiku35: @claude_3_5_haiku_config,
    haiku45: @claude_haiku_4_5_config,
    sonnet35: @claude_3_5_v2_sonnet_config,
    sonnet37: @claude_3_7_sonnet_config,
    sonnet40: @claude_sonnet_4_config,
    sonnet45: @claude_sonnet_4_5_config,
    sonnet46: @claude_sonnet_4_6_config,
    opus40: @claude_opus_4_config,
    opus41: @claude_opus_4_1_config,
    opus45: @claude_opus_4_5_config,
    opus46: @claude_opus_4_6_config
  }

  # ── Accessors ───────────────────────────────────────────────────────────

  @doc "Return the complete map of all model configs keyed by short name."
  @spec all_model_configs() :: %{model_key() => model_config()}
  def all_model_configs, do: @all_model_configs

  @doc "Return the list of canonical first-party model IDs."
  @spec canonical_model_ids() :: [String.t()]
  def canonical_model_ids do
    Enum.map(@all_model_configs, fn {_, cfg} -> cfg.first_party end)
  end

  @doc """
  Return a map from canonical first-party model ID to model key.

  Used to apply `settings.modelOverrides`.
  """
  @spec canonical_id_to_key() :: %{String.t() => model_key()}
  def canonical_id_to_key do
    Map.new(@all_model_configs, fn {key, cfg} -> {cfg.first_party, key} end)
  end

  # ── Per-model config getters ────────────────────────────────────────────

  @doc false
  def claude_3_7_sonnet_config, do: @claude_3_7_sonnet_config
  @doc false
  def claude_3_5_v2_sonnet_config, do: @claude_3_5_v2_sonnet_config
  @doc false
  def claude_3_5_haiku_config, do: @claude_3_5_haiku_config
  @doc false
  def claude_haiku_4_5_config, do: @claude_haiku_4_5_config
  @doc false
  def claude_sonnet_4_config, do: @claude_sonnet_4_config
  @doc false
  def claude_sonnet_4_5_config, do: @claude_sonnet_4_5_config
  @doc false
  def claude_opus_4_config, do: @claude_opus_4_config
  @doc false
  def claude_opus_4_1_config, do: @claude_opus_4_1_config
  @doc false
  def claude_opus_4_5_config, do: @claude_opus_4_5_config
  @doc false
  def claude_opus_4_6_config, do: @claude_opus_4_6_config
  @doc false
  def claude_sonnet_4_6_config, do: @claude_sonnet_4_6_config

  @doc """
  Look up the model string for a given model key and the active provider.
  """
  @spec get_model_string(model_key()) :: String.t()
  def get_model_string(key) do
    config = Map.fetch!(@all_model_configs, key)
    provider = Providers.get_api_provider()
    Map.fetch!(config, provider)
  end

  @doc """
  Return a map of all model strings for the active provider.
  Mirrors `getBuiltinModelStrings(provider)` from the TS source.
  """
  @spec get_builtin_model_strings(Providers.api_provider()) :: %{model_key() => String.t()}
  def get_builtin_model_strings(provider) do
    Map.new(@all_model_configs, fn {key, cfg} -> {key, Map.fetch!(cfg, provider)} end)
  end
end
