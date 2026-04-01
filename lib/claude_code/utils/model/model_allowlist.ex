defmodule ClaudeCode.Utils.Model.ModelAllowlist do
  @moduledoc """
  Model allowlist checking.

  Ported from: src/utils/model/modelAllowlist.ts

  Determines whether a given model string is permitted by the
  `availableModels` list in the user's settings.

  ## Matching tiers

  1. Family aliases (`"opus"`, `"sonnet"`, `"haiku"`) — wildcard for the
     entire family, UNLESS more-specific entries for that family also exist
     (e.g., `"opus-4-5"`).  In that case, only the specific entries apply.
  2. Version prefixes (`"opus-4-5"`, `"claude-opus-4-5"`) — any build of
     that version at a segment boundary.
  3. Full model IDs (`"claude-opus-4-5-20251101"`) — exact match only.

  When `availableModels` is absent from settings, all models are allowed.
  """

  alias ClaudeCode.Utils.Model.Aliases

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Return true if `model` is permitted by the `availableModels` allowlist.

  If no allowlist is configured, returns true unconditionally.
  """
  @spec is_model_allowed?(String.t()) :: boolean()
  def is_model_allowed?(model) do
    settings = Application.get_env(:claude_code, :settings, %{})
    available_models = Map.get(settings, :available_models)

    cond do
      is_nil(available_models) ->
        # No restrictions
        true

      available_models == [] ->
        # Empty allowlist blocks all user-specified models
        false

      true ->
        check_allowlist(model, available_models)
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp check_allowlist(model, available_models) do
    resolved_model = resolve_overridden(model)
    normalized_model = String.trim(resolved_model) |> String.downcase()
    normalized_allowlist = Enum.map(available_models, &(String.trim(&1) |> String.downcase()))

    # Direct match (alias-to-alias or full-name-to-full-name).
    # Skip family aliases that have been narrowed by specific entries.
    direct_match =
      Enum.member?(normalized_allowlist, normalized_model) &&
        (!Aliases.is_model_family_alias?(normalized_model) ||
           !family_has_specific_entries?(normalized_model, normalized_allowlist))

    if direct_match do
      true
    else
      family_alias_match?(normalized_model, normalized_allowlist) ||
        alias_resolution_match?(normalized_model, normalized_allowlist) ||
        version_prefix_match?(normalized_model, normalized_allowlist)
    end
  end

  # Family-level aliases in the allowlist match any model in that family,
  # but only if no more specific entries for that family exist.
  defp family_alias_match?(normalized_model, normalized_allowlist) do
    Enum.any?(normalized_allowlist, fn entry ->
      Aliases.is_model_family_alias?(entry) &&
        !family_has_specific_entries?(entry, normalized_allowlist) &&
        model_belongs_to_family?(normalized_model, entry)
    end)
  end

  # If the input model is an alias, resolve it and check whether the resolved
  # name is in the list; also check the reverse direction.
  defp alias_resolution_match?(normalized_model, normalized_allowlist) do
    # Forward: resolve input alias → check if result is in allowlist
    forward =
      if Aliases.is_model_alias?(normalized_model) do
        alias ClaudeCode.Utils.Model.Model
        resolved = String.downcase(Model.parse_user_specified_model(normalized_model))
        Enum.member?(normalized_allowlist, resolved)
      else
        false
      end

    # Reverse: resolve each non-family alias in the allowlist → check if it
    # resolves to our model
    reverse =
      Enum.any?(normalized_allowlist, fn entry ->
        !Aliases.is_model_family_alias?(entry) && Aliases.is_model_alias?(entry) &&
          (fn ->
             alias ClaudeCode.Utils.Model.Model
             String.downcase(Model.parse_user_specified_model(entry)) == normalized_model
           end).()
      end)

    forward || reverse
  end

  # Version-prefix matching: "opus-4-5" or "claude-opus-4-5" matches
  # "claude-opus-4-5-20251101" at a segment boundary.
  defp version_prefix_match?(normalized_model, normalized_allowlist) do
    Enum.any?(normalized_allowlist, fn entry ->
      !Aliases.is_model_family_alias?(entry) && !Aliases.is_model_alias?(entry) &&
        model_matches_version_prefix?(normalized_model, entry)
    end)
  end

  # Check if a family alias is narrowed by more specific entries in the allowlist.
  defp family_has_specific_entries?(family, allowlist) do
    Enum.any?(allowlist, fn entry ->
      if Aliases.is_model_family_alias?(entry) do
        false
      else
        idx = :binary.match(entry, family)

        case idx do
          :nomatch ->
            false

          {start, len} ->
            after_family = start + len

            after_family == byte_size(entry) ||
              String.at(entry, after_family) == "-"
        end
      end
    end)
  end

  # Check if model belongs to a given family.
  defp model_belongs_to_family?(model, family) do
    if String.contains?(model, family) do
      true
    else
      if Aliases.is_model_alias?(model) do
        alias ClaudeCode.Utils.Model.Model
        resolved = String.downcase(Model.parse_user_specified_model(model))
        String.contains?(resolved, family)
      else
        false
      end
    end
  end

  # Check if model name starts with a prefix at a segment boundary.
  defp prefix_matches_model?(model_name, prefix) do
    if String.starts_with?(model_name, prefix) do
      model_name == prefix ||
        String.at(model_name, byte_size(prefix)) == "-"
    else
      false
    end
  end

  defp model_matches_version_prefix?(model, entry) do
    resolved_model =
      if Aliases.is_model_alias?(model) do
        alias ClaudeCode.Utils.Model.Model
        String.downcase(Model.parse_user_specified_model(model))
      else
        model
      end

    # Try entry as-is (e.g. "claude-opus-4-5")
    if prefix_matches_model?(resolved_model, entry) do
      true
    else
      # Try with "claude-" prefix (e.g. "opus-4-5" → "claude-opus-4-5")
      !String.starts_with?(entry, "claude-") &&
        prefix_matches_model?(resolved_model, "claude-#{entry}")
    end
  end

  defp resolve_overridden(model) do
    alias ClaudeCode.Utils.Model.ModelStrings
    ModelStrings.resolve_overridden_model(model)
  end
end
