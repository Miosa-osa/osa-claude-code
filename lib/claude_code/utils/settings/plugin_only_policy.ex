defmodule ClaudeCode.Utils.Settings.PluginOnlyPolicy do
  @moduledoc """
  Enforces the `strictPluginOnlyCustomization` managed policy.

  Mirrors `pluginOnlyPolicy.ts`.

  When an administrator sets `strictPluginOnlyCustomization` in managed
  settings, certain customization surfaces (skills, agents, hooks, mcp) are
  locked so that only plugin-provided and admin-provided sources can contribute
  to them.  User-level (`~/.claude/*`) and project-level (`.claude/*`) sources
  are skipped for locked surfaces.
  """

  alias ClaudeCode.Utils.Settings.Settings

  @type customization_surface :: :skills | :agents | :hooks | :mcp

  # Sources that bypass the policy because they are admin-trusted:
  # - :plugin        — gated separately by strictKnownMarketplaces
  # - :policy_settings — from managed settings (admin-controlled by definition)
  # - :built_in / "built-in" / "builtin" / "bundled" — ship with the CLI
  @admin_trusted_sources MapSet.new([
    "plugin",
    "policySettings",
    "built-in",
    "builtin",
    "bundled"
  ])

  @doc """
  Check whether `surface` is locked to plugin-only sources by the managed
  `strictPluginOnlyCustomization` policy.

  * `true` locks all four surfaces.
  * A list like `["skills", "hooks"]` locks only those surfaces.
  * Absent / `nil` → nothing locked (the default).
  """
  @spec restricted_to_plugin_only?(customization_surface()) :: boolean()
  def restricted_to_plugin_only?(surface) do
    policy =
      (Settings.get_settings_for_source(:policy_settings) || %{})
      |> Map.get("strictPluginOnlyCustomization")

    surface_str = Atom.to_string(surface)

    case policy do
      true ->
        true

      list when is_list(list) ->
        surface_str in list

      _ ->
        false
    end
  end

  @doc """
  Returns `true` if `source` is admin-trusted and therefore bypasses the
  `strictPluginOnlyCustomization` lock.

  Use this for per-item checks where the item carries a source tag but the
  surface's filesystem loader has already run.

  Pattern at call sites:
      allowed = !restricted_to_plugin_only?(surface) || source_admin_trusted?(item.source)
      if item.hooks && allowed, do: register(...)
  """
  @spec source_admin_trusted?(String.t() | atom() | nil) :: boolean()
  def source_admin_trusted?(nil), do: false

  def source_admin_trusted?(source) when is_atom(source) do
    source_admin_trusted?(Atom.to_string(source))
  end

  def source_admin_trusted?(source) when is_binary(source) do
    MapSet.member?(@admin_trusted_sources, source)
  end
end
