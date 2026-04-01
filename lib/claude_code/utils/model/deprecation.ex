defmodule ClaudeCode.Utils.Model.Deprecation do
  @moduledoc """
  Model deprecation information and warnings.

  Ported from: src/utils/model/deprecation.ts

  Contains a static map of deprecated model substrings to their retirement
  dates per provider.  `get_model_deprecation_warning/1` returns a formatted
  warning string when the given model ID matches a deprecated entry.
  """

  alias ClaudeCode.Utils.Model.Providers

  @type deprecation_entry :: %{
          model_name: String.t(),
          retirement_dates: %{
            first_party: String.t() | nil,
            bedrock: String.t() | nil,
            vertex: String.t() | nil,
            foundry: String.t() | nil
          }
        }

  # Deprecated models and their retirement dates by provider.
  # Keys are lowercase substrings to match in model IDs.
  @deprecated_models %{
    "claude-3-opus" => %{
      model_name: "Claude 3 Opus",
      retirement_dates: %{
        first_party: "January 5, 2026",
        bedrock: "January 15, 2026",
        vertex: "January 5, 2026",
        foundry: "January 5, 2026"
      }
    },
    "claude-3-7-sonnet" => %{
      model_name: "Claude 3.7 Sonnet",
      retirement_dates: %{
        first_party: "February 19, 2026",
        bedrock: "April 28, 2026",
        vertex: "May 11, 2026",
        foundry: "February 19, 2026"
      }
    },
    "claude-3-5-haiku" => %{
      model_name: "Claude 3.5 Haiku",
      retirement_dates: %{
        first_party: "February 19, 2026",
        bedrock: nil,
        vertex: nil,
        foundry: nil
      }
    }
  }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return a deprecation warning string for `model_id`, or `nil` if the model
  is not deprecated (or not yet retired for the active provider).
  """
  @spec get_model_deprecation_warning(String.t() | nil) :: String.t() | nil
  def get_model_deprecation_warning(nil), do: nil

  def get_model_deprecation_warning(model_id) do
    case get_deprecated_model_info(model_id) do
      {:deprecated, model_name, retirement_date} ->
        "⚠ #{model_name} will be retired on #{retirement_date}. Consider switching to a newer model."

      :not_deprecated ->
        nil
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp get_deprecated_model_info(model_id) do
    lowercase_id = String.downcase(model_id)
    provider = Providers.get_api_provider()

    result =
      Enum.find_value(@deprecated_models, nil, fn {key, entry} ->
        retirement_date = Map.get(entry.retirement_dates, provider)

        if String.contains?(lowercase_id, key) && retirement_date do
          {:deprecated, entry.model_name, retirement_date}
        else
          nil
        end
      end)

    result || :not_deprecated
  end
end
