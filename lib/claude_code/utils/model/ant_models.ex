defmodule ClaudeCode.Utils.Model.AntModels do
  @moduledoc """
  Ant-internal model configuration.

  Ported from: src/utils/model/antModels.ts

  When `USER_TYPE=ant`, the active model list and defaults are driven by a
  feature-flag value (`tengu_ant_model_override`) rather than the standard
  public model tiers.

  In this Elixir port, the GrowthBook feature-flag call is replaced by reading
  the override from `Application.get_env(:claude_code, :ant_model_override)`.
  Wire the GrowthBook integration to populate that key when available.
  """

  @type effort_level :: :low | :medium | :high | :auto

  @type ant_model :: %{
          required(:alias) => String.t(),
          required(:model) => String.t(),
          required(:label) => String.t(),
          optional(:description) => String.t() | nil,
          optional(:default_effort_value) => number() | nil,
          optional(:default_effort_level) => effort_level() | nil,
          optional(:context_window) => non_neg_integer() | nil,
          optional(:default_max_tokens) => non_neg_integer() | nil,
          optional(:upper_max_tokens_limit) => non_neg_integer() | nil,
          optional(:always_on_thinking) => boolean() | nil
        }

  @type ant_model_switch_callout_config :: %{
          optional(:model_alias) => String.t(),
          required(:description) => String.t(),
          required(:version) => String.t()
        }

  @type ant_model_override_config :: %{
          optional(:default_model) => String.t() | nil,
          optional(:default_model_effort_level) => effort_level() | nil,
          optional(:default_system_prompt_suffix) => String.t() | nil,
          optional(:ant_models) => [ant_model()] | nil,
          optional(:switch_callout) => ant_model_switch_callout_config() | nil
        }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return the ant model override config, or `nil` when not in ant mode.

  In the Elixir port, the config is read from
  `Application.get_env(:claude_code, :ant_model_override)`.
  Populate this key via the GrowthBook / feature-flag integration.
  """
  @spec get_ant_model_override_config() :: ant_model_override_config() | nil
  def get_ant_model_override_config do
    if System.get_env("USER_TYPE") != "ant" do
      nil
    else
      Application.get_env(:claude_code, :ant_model_override)
    end
  end

  @doc """
  Return the list of ant-only model definitions.

  Returns an empty list when not in ant mode or when no models are configured.
  """
  @spec get_ant_models() :: [ant_model()]
  def get_ant_models do
    case get_ant_model_override_config() do
      nil -> []
      config -> Map.get(config, :ant_models) || []
    end
  end

  @doc """
  Resolve a model alias or model ID to its `AntModel` definition.

  Matches by `:alias` field (exact) or by substring of `:model` field
  (case-insensitive).  Returns `nil` when not in ant mode or no match found.
  """
  @spec resolve_ant_model(String.t() | nil) :: ant_model() | nil
  def resolve_ant_model(nil), do: nil

  def resolve_ant_model(model) do
    if System.get_env("USER_TYPE") != "ant" do
      nil
    else
      lower = String.downcase(model)

      Enum.find(get_ant_models(), fn m ->
        m[:alias] == model || String.contains?(lower, String.downcase(m[:model]))
      end)
    end
  end
end
