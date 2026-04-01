defmodule ClaudeCode.Utils.Model.Aliases do
  @moduledoc """
  Model alias definitions and helpers.

  Ported from: src/utils/model/aliases.ts

  Model aliases are short names (e.g. `"sonnet"`, `"opus"`) that resolve to
  the current default model for that family.  A special `"[1m]"` suffix on
  any alias enables the 1M-context variant.
  """

  @model_aliases ~w(sonnet opus haiku best sonnet[1m] opus[1m] opusplan)

  @model_family_aliases ~w(sonnet opus haiku)

  @doc "Return all known model alias strings."
  @spec model_aliases() :: [String.t()]
  def model_aliases, do: @model_aliases

  @doc "Return bare family aliases (without 1M suffix or opusplan)."
  @spec model_family_aliases() :: [String.t()]
  def model_family_aliases, do: @model_family_aliases

  @doc "Return true if `model` is a recognised model alias."
  @spec is_model_alias?(String.t()) :: boolean()
  def is_model_alias?(model), do: model in @model_aliases

  @doc "Return true if `model` is a bare model-family alias."
  @spec is_model_family_alias?(String.t()) :: boolean()
  def is_model_family_alias?(model), do: model in @model_family_aliases
end
