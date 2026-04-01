defmodule ClaudeCode.Utils.Settings.Types do
  @moduledoc """
  Type definitions and schema structures for Claude Code settings.

  Mirrors the Zod-based `SettingsSchema` from `settings/types.ts`, translated to
  Elixir structs and runtime validation helpers.  The primary representation of a
  settings file is `ClaudeCode.Utils.Settings.Types.SettingsJson` — a plain map
  whose keys follow the camelCase convention from the JSON files (kept as strings
  for lossless round-trip serialisation).

  Customisation surfaces that can be locked by `strictPluginOnlyCustomization`:
  """

  @customization_surfaces [:skills, :agents, :hooks, :mcp]

  @type customization_surface :: :skills | :agents | :hooks | :mcp

  @spec customization_surfaces() :: [customization_surface()]
  def customization_surfaces, do: @customization_surfaces

  # ---------------------------------------------------------------------------
  # Permissions
  # ---------------------------------------------------------------------------

  @typedoc """
  Permissions section of a settings file.

  * `allow`  — rules granting automatic approval
  * `deny`   — rules that block the operation
  * `ask`    — rules that always prompt for confirmation
  * `default_mode` — base permission mode
  * `disable_bypass_permissions_mode` — when set to `"disable"`, prevents bypass
  * `additional_directories` — extra dirs included in the permission scope
  """
  @type permissions_settings :: %{
          optional(:allow) => [String.t()],
          optional(:deny) => [String.t()],
          optional(:ask) => [String.t()],
          optional(:default_mode) =>
            :accept_edits | :plan | :bypass_permissions | :default | :auto,
          optional(:disable_bypass_permissions_mode) => :disable,
          optional(:disable_auto_mode) => :disable,
          optional(:additional_directories) => [String.t()]
        }

  # ---------------------------------------------------------------------------
  # MCP server entry schemas
  # ---------------------------------------------------------------------------

  @typedoc """
  An entry in the enterprise MCP server allowlist.  Exactly one of
  `server_name`, `server_command`, or `server_url` must be set.
  """
  @type allowed_mcp_server_entry ::
          %{server_name: String.t()}
          | %{server_command: [String.t(), ...]}
          | %{server_url: String.t()}

  @typedoc """
  An entry in the enterprise MCP server denylist.  Exactly one of
  `server_name`, `server_command`, or `server_url` must be set.
  """
  @type denied_mcp_server_entry ::
          %{server_name: String.t()}
          | %{server_command: [String.t(), ...]}
          | %{server_url: String.t()}

  # ---------------------------------------------------------------------------
  # Extra marketplace (settings-defined)
  # ---------------------------------------------------------------------------

  @typedoc """
  An extra marketplace entry declared directly in a settings file.
  The `source` field follows the `MarketplaceSource` schema from the plugins
  subsystem.
  """
  @type extra_known_marketplace :: %{
          required(:source) => map(),
          optional(:install_location) => String.t(),
          optional(:auto_update) => boolean()
        }

  # ---------------------------------------------------------------------------
  # Hooks
  # ---------------------------------------------------------------------------

  @typedoc "Raw hooks settings map (mirrors HooksSettings from TS)."
  @type hooks_settings :: map()

  # ---------------------------------------------------------------------------
  # Top-level SettingsJson
  # ---------------------------------------------------------------------------

  @typedoc """
  The full settings object corresponding to a Claude Code settings.json file.

  All keys are atoms matching the camelCase JSON field names, stripped and
  downcased to snake_case.  Unknown keys encountered during parsing are
  preserved in a `:__extra__` key so round-trip writes do not lose them.
  """
  @type settings_json :: map()

  # ---------------------------------------------------------------------------
  # Validation helpers
  # ---------------------------------------------------------------------------

  @doc """
  Validate a raw (already-decoded) settings map against the schema.

  Returns `{:ok, settings}` when valid, or `{:error, errors}` where `errors`
  is a list of `ClaudeCode.Utils.Settings.Validation.ValidationError` maps.
  """
  @spec validate(map()) :: {:ok, settings_json()} | {:error, [map()]}
  def validate(data) when is_map(data) do
    ClaudeCode.Utils.Settings.Validation.validate_settings(data)
  end

  def validate(_), do: {:error, [%{path: "", message: "Expected object, got non-map"}]}

  @doc """
  Merge two settings maps, applying the customised merge semantics:

  * Lists are **concatenated and deduplicated** (union).
  * All other scalars and maps use standard deep merge (right wins).
  * A key explicitly set to `nil` in `overrides` deletes the key in the result.
  """
  @spec merge(settings_json(), settings_json()) :: settings_json()
  def merge(base, overrides) when is_map(base) and is_map(overrides) do
    Map.merge(base, overrides, fn _key, left, right ->
      merge_value(left, right)
    end)
  end

  defp merge_value(left, right) when is_list(left) and is_list(right) do
    # Concatenate and deduplicate (preserving order, left first)
    (left ++ right) |> Enum.uniq()
  end

  defp merge_value(_left, nil), do: :__delete__
  defp merge_value(_left, right) when not is_map(right), do: right

  defp merge_value(left, right) when is_map(left) and is_map(right) do
    merge(left, right)
  end

  defp merge_value(_left, right), do: right

  @doc """
  Post-process a merged map to remove keys whose value is `:__delete__`.
  """
  @spec apply_deletions(map()) :: map()
  def apply_deletions(map) when is_map(map) do
    map
    |> Enum.reject(fn {_k, v} -> v == :__delete__ end)
    |> Enum.map(fn {k, v} when is_map(v) -> {k, apply_deletions(v)}; pair -> pair end)
    |> Map.new()
  end

  @doc """
  Validate that an MCP server entry has exactly one of the three identifying
  fields.  Returns `:ok` or `{:error, message}`.
  """
  @spec validate_mcp_server_entry(map()) :: :ok | {:error, String.t()}
  def validate_mcp_server_entry(entry) when is_map(entry) do
    fields = [:server_name, :server_command, :server_url]
    defined = Enum.count(fields, &Map.has_key?(entry, &1))

    if defined == 1 do
      :ok
    else
      {:error, ~S|Entry must have exactly one of "serverName", "serverCommand", or "serverUrl"|}
    end
  end

  def validate_mcp_server_entry(_),
    do: {:error, "MCP server entry must be a map"}

  @doc """
  Returns the list of nested keys that are expanded for managed-settings
  logging (one level deep).
  """
  @spec managed_settings_expandable_keys() :: [String.t()]
  def managed_settings_expandable_keys, do: ["permissions", "sandbox", "hooks"]

  @doc """
  Surfaces lockable by `strictPluginOnlyCustomization`.
  """
  @spec customization_surfaces_list() :: [String.t()]
  def customization_surfaces_list,
    do: Enum.map(@customization_surfaces, &Atom.to_string/1)
end
