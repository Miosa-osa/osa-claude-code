defmodule ClaudeCode.Utils.Permissions.PermissionUpdate do
  @moduledoc """
  Permission update types, application helpers, and persistence.

  Ported from: src/utils/permissions/PermissionUpdate.ts

  A `t:permission_update/0` is a command-pattern value that describes a change
  to the in-memory `ToolPermissionContext` and, optionally, to a persisted
  settings file.

  ## Update types

  - `{:add_rules, rules, behavior, destination}` — append rules
  - `{:replace_rules, rules, behavior, destination}` — replace all rules for the destination
  - `{:remove_rules, rules, behavior, destination}` — delete specific rules
  - `{:set_mode, mode, destination}` — change the permission mode
  - `{:add_directories, dirs, destination}` — add additional working directories
  - `{:remove_directories, dirs, destination}` — remove additional working directories

  ## Destinations

  - `:user_settings` — `~/.claude/settings.json`
  - `:project_settings` — `.claude/settings.json` in the project root
  - `:local_settings` — `.claude/settings.local.json` (gitignored)
  - `:session` — in-memory only, discarded on exit
  - `:cli_arg` — injected at startup from CLI flags
  """

  require Logger

  alias ClaudeCode.Utils.Permissions.PermissionRuleParser

  @type permission_update_destination ::
          :user_settings
          | :project_settings
          | :local_settings
          | :session
          | :cli_arg

  @type additional_working_directory :: %{
          path: String.t(),
          source: permission_update_destination()
        }

  @type working_directory_source :: permission_update_destination()

  @type permission_update ::
          {:add_rules, rules :: [map()], behavior :: atom(), destination :: permission_update_destination()}
          | {:replace_rules, rules :: [map()], behavior :: atom(), destination :: permission_update_destination()}
          | {:remove_rules, rules :: [map()], behavior :: atom(), destination :: permission_update_destination()}
          | {:set_mode, mode :: atom(), destination :: permission_update_destination()}
          | {:add_directories, dirs :: [String.t()], destination :: permission_update_destination()}
          | {:remove_directories, dirs :: [String.t()], destination :: permission_update_destination()}

  @editable_sources [:user_settings, :project_settings, :local_settings]

  @doc """
  Returns true if the destination is a persistable settings source.
  Session and CLI-arg destinations are ephemeral.
  """
  @spec supports_persistence?(permission_update_destination()) :: boolean()
  def supports_persistence?(destination) do
    destination in @editable_sources
  end

  @doc """
  Extracts all `rule_value` maps from a list of `add_rules` updates.
  Other update types contribute no rules.
  """
  @spec extract_rules([permission_update()] | nil) :: [map()]
  def extract_rules(nil), do: []

  def extract_rules(updates) do
    Enum.flat_map(updates, fn
      {:add_rules, rules, _behavior, _dest} -> rules
      _ -> []
    end)
  end

  @doc "Returns true if any of the updates contain add_rules entries."
  @spec has_rules?([permission_update()] | nil) :: boolean()
  def has_rules?(updates), do: extract_rules(updates) != []

  @doc """
  Applies a single permission update to the given context map and returns the
  updated context.

  The context map is expected to have at least these keys:
  - `:mode`
  - `:always_allow_rules` — `%{source => [string]}`
  - `:always_deny_rules`
  - `:always_ask_rules`
  - `:additional_working_directories` — `%{path => additional_working_directory}`
  """
  @spec apply_update(map(), permission_update()) :: map()
  def apply_update(context, update)

  def apply_update(context, {:set_mode, mode, _dest}) do
    Logger.debug("Applying permission update: Setting mode to '#{mode}'")
    %{context | mode: mode}
  end

  def apply_update(context, {:add_rules, rules, behavior, destination}) do
    rule_kind = rule_kind_for_behavior(behavior)
    rule_strings = Enum.map(rules, &PermissionRuleParser.to_string/1)
    Logger.debug("Applying permission update: Adding #{length(rules)} #{behavior} rule(s) to destination '#{destination}'")

    existing = get_in(context, [rule_kind, destination]) || []

    put_in(context, [rule_kind, destination], existing ++ rule_strings)
  end

  def apply_update(context, {:replace_rules, rules, behavior, destination}) do
    rule_kind = rule_kind_for_behavior(behavior)
    rule_strings = Enum.map(rules, &PermissionRuleParser.to_string/1)
    Logger.debug("Replacing all #{behavior} rules for destination '#{destination}' with #{length(rules)} rule(s)")

    put_in(context, [rule_kind, destination], rule_strings)
  end

  def apply_update(context, {:remove_rules, rules, behavior, destination}) do
    rule_kind = rule_kind_for_behavior(behavior)
    rule_strings = rules |> Enum.map(&PermissionRuleParser.to_string/1) |> MapSet.new()
    Logger.debug("Applying permission update: Removing #{length(rules)} #{behavior} rule(s) from source '#{destination}'")

    existing = get_in(context, [rule_kind, destination]) || []
    filtered = Enum.reject(existing, &MapSet.member?(rule_strings, &1))

    put_in(context, [rule_kind, destination], filtered)
  end

  def apply_update(context, {:add_directories, dirs, destination}) do
    Logger.debug("Applying permission update: Adding #{length(dirs)} directories with destination '#{destination}'")

    new_dirs =
      Enum.reduce(dirs, context.additional_working_directories, fn dir, acc ->
        Map.put(acc, dir, %{path: dir, source: destination})
      end)

    %{context | additional_working_directories: new_dirs}
  end

  def apply_update(context, {:remove_directories, dirs, _destination}) do
    Logger.debug("Applying permission update: Removing #{length(dirs)} directories")

    new_dirs = Map.drop(context.additional_working_directories, dirs)
    %{context | additional_working_directories: new_dirs}
  end

  @doc """
  Applies a list of permission updates to the context in order.
  """
  @spec apply_updates(map(), [permission_update()]) :: map()
  def apply_updates(context, updates) do
    Enum.reduce(updates, context, &apply_update(&2, &1))
  end

  @doc """
  Creates a `Read` allow-rule suggestion for a directory path.

  Returns `nil` for the root directory (`/`), which is too broad to be a
  reasonable permission target.
  """
  @spec create_read_rule_suggestion(String.t(), permission_update_destination()) ::
          permission_update() | nil
  def create_read_rule_suggestion(dir_path, destination \\ :session) do
    # Normalise to forward-slash POSIX path
    posix_path = String.replace(dir_path, "\\", "/")

    if posix_path == "/" do
      nil
    else
      rule_content =
        if String.starts_with?(posix_path, "/") do
          "/#{posix_path}/**"
        else
          "#{posix_path}/**"
        end

      {:add_rules, [%{tool_name: "Read", rule_content: rule_content}], :allow, destination}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec rule_kind_for_behavior(atom()) :: atom()
  defp rule_kind_for_behavior(:allow), do: :always_allow_rules
  defp rule_kind_for_behavior(:deny), do: :always_deny_rules
  defp rule_kind_for_behavior(:ask), do: :always_ask_rules
end
