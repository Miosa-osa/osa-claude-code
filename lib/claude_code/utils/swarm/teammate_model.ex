defmodule ClaudeCode.Utils.Swarm.TeammateModel do
  @moduledoc """
  Default model selection for new teammates.

  Ported from: src/utils/swarm/teammateModel.ts

  When the user has never configured `teammateDefaultModel`, new teammates
  default to the Opus 4.6 model string for the active API provider.
  """

  alias ClaudeCode.Utils.Model.Configs
  alias ClaudeCode.Utils.Model.Providers

  @doc """
  Return the hardcoded fallback model ID for new teammates.

  Uses the Opus 4.6 config for the current API provider.
  """
  @spec get_hardcoded_teammate_model_fallback() :: String.t()
  def get_hardcoded_teammate_model_fallback do
    provider = Providers.get_api_provider()
    Configs.claude_opus_4_6_config()[provider]
  end
end
