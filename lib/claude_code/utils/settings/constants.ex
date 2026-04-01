defmodule ClaudeCode.Utils.Settings.Constants do
  @moduledoc """
  Constants and helpers for settings sources.

  All possible sources where settings can come from.
  Order matters — later sources override earlier ones:
    userSettings → projectSettings → localSettings → flagSettings → policySettings
  """

  @setting_sources [
    :user_settings,
    :project_settings,
    :local_settings,
    :flag_settings,
    :policy_settings
  ]

  @type setting_source ::
          :user_settings
          | :project_settings
          | :local_settings
          | :flag_settings
          | :policy_settings

  @type editable_setting_source ::
          :user_settings
          | :project_settings
          | :local_settings

  @type extended_source :: setting_source() | :cli_arg | :command | :session

  @doc "All setting sources in merge-priority order (lowest to highest)."
  @spec setting_sources() :: [setting_source()]
  def setting_sources, do: @setting_sources

  @doc "Editable sources (excludes read-only policy/flag)."
  @spec editable_sources() :: [editable_setting_source()]
  def editable_sources, do: [:user_settings, :project_settings, :local_settings]

  @doc "Sources where permission rules can be saved (display order)."
  @spec permission_rule_sources() :: [editable_setting_source()]
  def permission_rule_sources, do: [:local_settings, :project_settings, :user_settings]

  @doc "Short name for a source (e.g. for status displays)."
  @spec get_setting_source_name(setting_source()) :: String.t()
  def get_setting_source_name(:user_settings), do: "user"
  def get_setting_source_name(:project_settings), do: "project"
  def get_setting_source_name(:local_settings), do: "project, gitignored"
  def get_setting_source_name(:flag_settings), do: "cli flag"
  def get_setting_source_name(:policy_settings), do: "managed"

  @doc "Capitalised display name (for context/skills UI)."
  @spec get_source_display_name(setting_source() | :plugin | :built_in) :: String.t()
  def get_source_display_name(:user_settings), do: "User"
  def get_source_display_name(:project_settings), do: "Project"
  def get_source_display_name(:local_settings), do: "Local"
  def get_source_display_name(:flag_settings), do: "Flag"
  def get_source_display_name(:policy_settings), do: "Managed"
  def get_source_display_name(:plugin), do: "Plugin"
  def get_source_display_name(:built_in), do: "Built-in"

  @doc "Lowercase display name (for inline prose)."
  @spec get_setting_source_display_name_lowercase(extended_source()) :: String.t()
  def get_setting_source_display_name_lowercase(:user_settings), do: "user settings"
  def get_setting_source_display_name_lowercase(:project_settings), do: "shared project settings"
  def get_setting_source_display_name_lowercase(:local_settings), do: "project local settings"
  def get_setting_source_display_name_lowercase(:flag_settings), do: "command line arguments"
  def get_setting_source_display_name_lowercase(:policy_settings), do: "enterprise managed settings"
  def get_setting_source_display_name_lowercase(:cli_arg), do: "CLI argument"
  def get_setting_source_display_name_lowercase(:command), do: "command configuration"
  def get_setting_source_display_name_lowercase(:session), do: "current session"

  @doc "Capitalised display name (for UI labels)."
  @spec get_setting_source_display_name_capitalized(extended_source()) :: String.t()
  def get_setting_source_display_name_capitalized(:user_settings), do: "User settings"
  def get_setting_source_display_name_capitalized(:project_settings), do: "Shared project settings"
  def get_setting_source_display_name_capitalized(:local_settings), do: "Project local settings"
  def get_setting_source_display_name_capitalized(:flag_settings), do: "Command line arguments"
  def get_setting_source_display_name_capitalized(:policy_settings), do: "Enterprise managed settings"
  def get_setting_source_display_name_capitalized(:cli_arg), do: "CLI argument"
  def get_setting_source_display_name_capitalized(:command), do: "Command configuration"
  def get_setting_source_display_name_capitalized(:session), do: "Current session"

  @doc """
  Parse a comma-separated `--setting-sources` CLI flag value into a list of
  `setting_source` atoms.

  Accepted names: `user`, `project`, `local`.
  Raises `ArgumentError` on unknown names.
  """
  @spec parse_setting_sources_flag(String.t()) :: [setting_source()]
  def parse_setting_sources_flag(""), do: []

  def parse_setting_sources_flag(flag) do
    flag
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.map(fn
      "user" -> :user_settings
      "project" -> :project_settings
      "local" -> :local_settings
      other -> raise ArgumentError, "Invalid setting source: #{other}. Valid options are: user, project, local"
    end)
  end

  @doc """
  Get the enabled setting sources, always including `:policy_settings` and
  `:flag_settings` on top of whatever the bootstrap state allows.
  """
  @spec get_enabled_setting_sources() :: [setting_source()]
  def get_enabled_setting_sources do
    allowed = ClaudeCode.Bootstrap.State.get_allowed_setting_sources()

    [:policy_settings, :flag_settings | allowed]
    |> Enum.uniq()
    # Re-sort into canonical merge order so callers can iterate predictably.
    |> Enum.sort_by(fn src -> Enum.find_index(@setting_sources, &(&1 == src)) || 999 end)
  end

  @doc "Returns true if the given source is currently enabled."
  @spec setting_source_enabled?(setting_source()) :: boolean()
  def setting_source_enabled?(source) do
    source in get_enabled_setting_sources()
  end

  @doc "The JSON Schema URL for Claude Code settings."
  @spec claude_code_settings_schema_url() :: String.t()
  def claude_code_settings_schema_url,
    do: "https://json.schemastore.org/claude-code-settings.json"
end
