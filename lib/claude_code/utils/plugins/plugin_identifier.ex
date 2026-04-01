defmodule ClaudeCode.Utils.Plugins.PluginIdentifier do
  @moduledoc """
  Plugin identifier parsing and scope/source mapping utilities.

  Mirrors `plugins/pluginIdentifier.ts`.

  Plugin identifiers follow the format `name@marketplace`.
  """

  alias ClaudeCode.Utils.Plugins.Schemas
  alias ClaudeCode.Utils.Settings.Constants

  @type setting_source :: Constants.setting_source()
  @type plugin_scope :: Schemas.plugin_scope()
  @type extended_plugin_scope :: plugin_scope() | :flag

  # Scopes that are persisted to installed_plugins.json.  `:flag` is session-only.
  @type persistable_plugin_scope :: :managed | :user | :project | :local

  @doc "Map from `SettingSource` atom to plugin scope."
  @spec setting_source_to_scope() :: %{setting_source() => extended_plugin_scope()}
  def setting_source_to_scope do
    %{
      policy_settings: :managed,
      user_settings: :user,
      project_settings: :project,
      local_settings: :local,
      flag_settings: :flag
    }
  end

  @type parsed_plugin_identifier :: %{name: String.t(), marketplace: String.t() | nil}

  @doc """
  Parse a plugin identifier string into name and marketplace components.

  Only the first `@` is used as separator.  A string like `"plugin@mkt@other"`
  yields `%{name: "plugin", marketplace: "mkt"}`.
  """
  @spec parse_plugin_identifier(String.t()) :: parsed_plugin_identifier()
  def parse_plugin_identifier(plugin) when is_binary(plugin) do
    case String.split(plugin, "@", parts: 2) do
      [name, marketplace] -> %{name: name, marketplace: marketplace}
      [name] -> %{name: name, marketplace: nil}
    end
  end

  @doc """
  Build a plugin ID from `name` and optional `marketplace`.

  Returns `"name"` or `"name@marketplace"`.
  """
  @spec build_plugin_id(String.t(), String.t() | nil) :: String.t()
  def build_plugin_id(name, nil), do: name
  def build_plugin_id(name, marketplace), do: "#{name}@#{marketplace}"

  @doc "True if `marketplace` is an official Anthropic-controlled marketplace."
  @spec official_marketplace_name?(String.t() | nil) :: boolean()
  def official_marketplace_name?(nil), do: false

  def official_marketplace_name?(marketplace) when is_binary(marketplace) do
    MapSet.member?(Schemas.allowed_official_marketplace_names(), String.downcase(marketplace))
  end

  @doc """
  Convert a `plugin_scope` to the corresponding `EditableSettingSource`.

  Raises if `scope` is `:managed` (cannot install plugins to managed scope).
  """
  @spec scope_to_setting_source(plugin_scope()) :: Constants.editable_setting_source()
  def scope_to_setting_source(:managed),
    do: raise(ArgumentError, "Cannot install plugins to managed scope")

  def scope_to_setting_source(:user), do: :user_settings
  def scope_to_setting_source(:project), do: :project_settings
  def scope_to_setting_source(:local), do: :local_settings

  @doc """
  Convert an `EditableSettingSource` to the corresponding plugin scope.
  """
  @spec setting_source_to_plugin_scope(Constants.editable_setting_source()) ::
          :user | :project | :local
  def setting_source_to_plugin_scope(:user_settings), do: :user
  def setting_source_to_plugin_scope(:project_settings), do: :project
  def setting_source_to_plugin_scope(:local_settings), do: :local
end
