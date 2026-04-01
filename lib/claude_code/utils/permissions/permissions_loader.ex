defmodule ClaudeCode.Utils.Permissions.PermissionsLoader do
  @moduledoc """
  Loading, reading, and writing permission rules from settings files.

  Ported from: src/utils/permissions/permissionsLoader.ts

  This module is responsible for:
  - Loading all permission rules from disk (all enabled settings sources)
  - Converting raw settings JSON to typed `PermissionRule` structs
  - Adding rules to settings files (deduplicating)
  - Deleting rules from settings files
  - Checking managed-only policy flags

  ## Managed-only policy

  When `allow_managed_permission_rules_only` is set in policy (managed)
  settings, all user / project / local rules are ignored and only rules
  from `policy_settings` are evaluated. The "always allow" options are
  also hidden from the UI in this mode.
  """

  require Logger

  alias ClaudeCode.Utils.Permissions.PermissionRule
  alias ClaudeCode.Utils.Permissions.PermissionRuleParser

  @supported_behaviors [:allow, :deny, :ask]

  @editable_sources [:user_settings, :project_settings, :local_settings]

  # ── Policy checks ─────────────────────────────────────────────────────────

  @doc """
  Returns true when `allow_managed_permission_rules_only` is set in managed
  (policy) settings.
  """
  @spec should_allow_managed_permission_rules_only?() :: boolean()
  def should_allow_managed_permission_rules_only? do
    case get_settings_for_source(:policy_settings) do
      %{allow_managed_permission_rules_only: true} -> true
      _ -> false
    end
  end

  @doc """
  Returns true when "always allow" options should be shown in permission
  prompts. Hidden when `allow_managed_permission_rules_only` is active.
  """
  @spec should_show_always_allow_options?() :: boolean()
  def should_show_always_allow_options?, do: !should_allow_managed_permission_rules_only?()

  # ── Loading rules from disk ───────────────────────────────────────────────

  @doc """
  Loads all permission rules from all enabled settings sources.

  When `allow_managed_permission_rules_only` is active, only rules from
  `policy_settings` are returned.
  """
  @spec load_all_permission_rules_from_disk() :: [PermissionRule.permission_rule()]
  def load_all_permission_rules_from_disk do
    if should_allow_managed_permission_rules_only?() do
      get_permission_rules_for_source(:policy_settings)
    else
      enabled_sources()
      |> Enum.flat_map(&get_permission_rules_for_source/1)
    end
  end

  @doc "Loads permission rules from a specific settings source."
  @spec get_permission_rules_for_source(PermissionRule.permission_rule_source()) ::
          [PermissionRule.permission_rule()]
  def get_permission_rules_for_source(source) do
    source
    |> get_settings_for_source()
    |> settings_to_rules(source)
  end

  # ── Adding rules to settings ──────────────────────────────────────────────

  @doc """
  Adds permission rules to a settings file, deduplicating against existing rules.

  Returns `true` on success, `false` on failure or when managed-only mode is
  active.
  """
  @spec add_permission_rules_to_settings(
          %{rule_values: [map()], rule_behavior: atom()},
          atom()
        ) :: boolean()
  def add_permission_rules_to_settings(%{rule_values: [], rule_behavior: _}, _source), do: true

  def add_permission_rules_to_settings(_, _source) when :should_allow_managed do
    # Checked lazily so dialyzer doesn't complain; handled below
    false
  end

  def add_permission_rules_to_settings(%{rule_values: rule_values, rule_behavior: behavior}, source) do
    if should_allow_managed_permission_rules_only?() do
      false
    else
      rule_strings = Enum.map(rule_values, &PermissionRuleParser.to_string/1)

      settings =
        get_settings_for_source(source) ||
          get_settings_lenient(source) ||
          %{permissions: %{}}

      existing_permissions = Map.get(settings, :permissions, %{})
      existing_rules = Map.get(existing_permissions, behavior, [])

      # Normalise existing rules via roundtrip to catch legacy names
      existing_set =
        existing_rules
        |> Enum.map(fn raw ->
          raw |> PermissionRuleParser.from_string() |> PermissionRuleParser.to_string()
        end)
        |> MapSet.new()

      new_rules = Enum.reject(rule_strings, &MapSet.member?(existing_set, &1))

      if new_rules == [] do
        true
      else
        updated_settings = %{
          settings
          | permissions: Map.put(existing_permissions, behavior, existing_rules ++ new_rules)
        }

        case update_settings_for_source(source, updated_settings) do
          :ok -> true
          {:error, reason} ->
            Logger.error("Failed to add permission rules: #{inspect(reason)}")
            false
        end
      end
    end
  end

  @doc """
  Deletes a single permission rule from the given (editable) settings source.

  Returns `true` on success, `false` when the rule is not found or the source
  is not editable.
  """
  @spec delete_permission_rule_from_settings(map()) :: boolean()
  def delete_permission_rule_from_settings(%{source: source} = rule)
      when source in [:user_settings, :project_settings, :local_settings] do
    rule_string = PermissionRuleParser.to_string(rule.rule_value)
    settings = get_settings_for_source(source)

    with %{} <- settings,
         %{} = permissions <- Map.get(settings, :permissions),
         rules when is_list(rules) <- Map.get(permissions, rule.rule_behavior),
         true <- Enum.any?(rules, &(normalize_rule_entry(&1) == rule_string)) do
      filtered =
        Enum.reject(rules, fn raw -> normalize_rule_entry(raw) == rule_string end)

      updated = %{settings | permissions: Map.put(permissions, rule.rule_behavior, filtered)}

      case update_settings_for_source(source, updated) do
        :ok -> true
        {:error, _} -> false
      end
    else
      _ -> false
    end
  end

  def delete_permission_rule_from_settings(_rule), do: false

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec settings_to_rules(map() | nil, PermissionRule.permission_rule_source()) ::
          [PermissionRule.permission_rule()]
  defp settings_to_rules(nil, _source), do: []

  defp settings_to_rules(data, source) do
    permissions = Map.get(data, :permissions, %{})

    Enum.flat_map(@supported_behaviors, fn behavior ->
      rules_list = Map.get(permissions, behavior, [])

      Enum.map(rules_list, fn rule_string ->
        %{
          source: source,
          rule_behavior: behavior,
          rule_value: PermissionRuleParser.from_string(rule_string)
        }
      end)
    end)
  end

  @spec normalize_rule_entry(String.t()) :: String.t()
  defp normalize_rule_entry(raw) do
    raw |> PermissionRuleParser.from_string() |> PermissionRuleParser.to_string()
  end

  # ── Delegation to the settings layer ─────────────────────────────────────

  # These delegates keep the loader decoupled from a concrete settings module.
  # In production they call `ClaudeCode.Utils.Settings.get_for_source/1` etc.

  @spec get_settings_for_source(atom()) :: map() | nil
  defp get_settings_for_source(source) do
    ClaudeCode.Utils.Settings.get_for_source(source)
  rescue
    _ -> nil
  end

  @spec get_settings_lenient(atom()) :: map() | nil
  defp get_settings_lenient(source) do
    # Lenient read that avoids validation failures for unrelated fields (e.g. hooks).
    ClaudeCode.Utils.Settings.get_for_source_lenient(source)
  rescue
    _ -> nil
  end

  @spec update_settings_for_source(atom(), map()) :: :ok | {:error, term()}
  defp update_settings_for_source(source, settings) do
    ClaudeCode.Utils.Settings.update_for_source(source, settings)
  rescue
    e -> {:error, e}
  end

  @spec enabled_sources() :: [atom()]
  defp enabled_sources do
    ClaudeCode.Utils.Settings.enabled_sources()
  rescue
    _ -> @editable_sources
  end
end
