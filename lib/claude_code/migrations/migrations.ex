defmodule ClaudeCode.Migrations do
  @moduledoc """
  One-time configuration and settings migrations for Claude Code.

  Each migration function is idempotent — running it multiple times produces
  the same result as running it once. Completion tracking is done either via a
  flag stored in the global config map or by checking whether the source key
  still exists.

  ## Migrations

  | Function | Description |
  |---|---|
  | `migrate_auto_updates_to_settings/1` | Moves `autoUpdates: false` from global config to `settings.env.DISABLE_AUTOUPDATER` |
  | `migrate_bypass_permissions_accepted_to_settings/1` | Moves `bypassPermissionsModeAccepted` to `settings.skipDangerousModePermissionPrompt` |
  | `migrate_enable_all_project_mcp_servers_to_settings/2` | Migrates MCP server approval fields from project config to local settings |
  | `migrate_fennec_to_opus/1` | Remaps removed `fennec-*` model aliases to their Opus 4.6 equivalents |
  | `migrate_legacy_opus_to_current/1` | Migrates explicit Opus 4.0/4.1 model strings to the `"opus"` alias |
  | `migrate_opus_to_opus1m/1` | Migrates `"opus"` to `"opus[1m]"` for eligible Max/Team Premium subscribers |
  | `migrate_repl_bridge_enabled_to_remote_control_at_startup/1` | Renames `replBridgeEnabled` config key to `remoteControlAtStartup` |
  | `migrate_sonnet1m_to_sonnet45/1` | Pins `"sonnet[1m]"` users to explicit Sonnet 4.5 model string |
  | `migrate_sonnet45_to_sonnet46/1` | Migrates explicit Sonnet 4.5 strings back to `"sonnet"` alias for Pro/Max/Team |
  | `reset_auto_mode_opt_in_for_default_offer/1` | Clears `skipAutoPermissionPrompt` so affected users see the new default-mode dialog |
  | `reset_pro_to_opus_default/2` | Records the Pro -> Opus 4.5 default promotion timestamp for first-party subscribers |

  ## Config / settings conventions

  The migration functions accept explicit config and settings maps rather than
  reading them from the process environment. Callers should pass the current
  state and thread the returned `{updated_config, updated_settings}` tuple back
  to their config store. This makes the functions fully pure and trivially
  testable.

  ### Config map keys (camelCase string keys as in the original JSON)

      %{
        "autoUpdates" => false,
        "autoUpdatesProtectedForNative" => true,
        "bypassPermissionsModeAccepted" => true,
        "replBridgeEnabled" => true,
        "remoteControlAtStartup" => false,
        "sonnet1m45MigrationComplete" => true,
        "opusProMigrationComplete" => true,
        "opusProMigrationTimestamp" => 1_700_000_000_000,
        "legacyOpusMigrationTimestamp" => 1_700_000_000_000,
        "sonnet45To46MigrationTimestamp" => 1_700_000_000_000,
        "hasResetAutoModeOptInForDefaultOffer" => true,
        "numStartups" => 5,
        "userType" => "ant" | "external",
        "apiProvider" => "firstParty" | "thirdParty",
        "subscriptionTier" => "pro" | "max" | "teamPremium" | nil
      }

  ### Settings map keys

      %{
        "model" => "opus" | "sonnet" | "sonnet[1m]" | ...,
        "fastMode" => true,
        "env" => %{"DISABLE_AUTOUPDATER" => "1"},
        "skipDangerousModePermissionPrompt" => true,
        "skipAutoPermissionPrompt" => true,
        "enableAllProjectMcpServers" => true,
        "enabledMcpjsonServers" => [...],
        "disabledMcpjsonServers" => [...],
        "permissions" => %{"defaultMode" => "auto"}
      }

  ### Project config map keys

      %{
        "enableAllProjectMcpServers" => true,
        "enabledMcpjsonServers" => [...],
        "disabledMcpjsonServers" => [...]
      }
  """

  require Logger

  @type global_config :: map()
  @type user_settings :: map()
  @type local_settings :: map()
  @type project_config :: map()

  # ---------------------------------------------------------------------------
  # migrateAutoUpdatesToSettings
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Move user-set `autoUpdates` preference to settings `env.DISABLE_AUTOUPDATER`.

  Only migrates when `autoUpdates` was explicitly set to `false` by user
  preference (not by the native protection flag). After migration the key is
  removed from global config.

  Returns `{updated_global_config, updated_user_settings}`.
  """
  @spec migrate_auto_updates_to_settings(global_config(), user_settings()) ::
          {global_config(), user_settings()}
  def migrate_auto_updates_to_settings(global_config, user_settings) do
    auto_updates = Map.get(global_config, "autoUpdates")
    protected = Map.get(global_config, "autoUpdatesProtectedForNative", false)

    if auto_updates != false or protected do
      {global_config, user_settings}
    else
      new_env =
        user_settings
        |> Map.get("env", %{})
        |> Map.put("DISABLE_AUTOUPDATER", "1")

      new_settings = Map.put(user_settings, "env", new_env)

      new_config =
        global_config
        |> Map.delete("autoUpdates")
        |> Map.delete("autoUpdatesProtectedForNative")

      Logger.debug("[migrations] migrate_auto_updates_to_settings: migrated")
      {new_config, new_settings}
    end
  end

  # ---------------------------------------------------------------------------
  # migrateBypassPermissionsAcceptedToSettings
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Move `bypassPermissionsModeAccepted` from global config to
  `settings.skipDangerousModePermissionPrompt`.

  Idempotent — only writes if the settings key is not already set.

  Returns `{updated_global_config, updated_user_settings}`.
  """
  @spec migrate_bypass_permissions_accepted_to_settings(global_config(), user_settings()) ::
          {global_config(), user_settings()}
  def migrate_bypass_permissions_accepted_to_settings(global_config, user_settings) do
    if not Map.get(global_config, "bypassPermissionsModeAccepted", false) do
      {global_config, user_settings}
    else
      new_settings =
        if Map.has_key?(user_settings, "skipDangerousModePermissionPrompt") do
          user_settings
        else
          Map.put(user_settings, "skipDangerousModePermissionPrompt", true)
        end

      new_config = Map.delete(global_config, "bypassPermissionsModeAccepted")

      Logger.debug("[migrations] migrate_bypass_permissions_accepted_to_settings: migrated")
      {new_config, new_settings}
    end
  end

  # ---------------------------------------------------------------------------
  # migrateEnableAllProjectMcpServersToSettings
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Move MCP server approval fields from project config to local settings.

  Migrates `enableAllProjectMcpServers`, `enabledMcpjsonServers`, and
  `disabledMcpjsonServers` from the project config map to local settings. Lists
  are merged (deduped). Fields are removed from project config after migration.

  Returns `{updated_project_config, updated_local_settings}`.
  """
  @spec migrate_enable_all_project_mcp_servers_to_settings(project_config(), local_settings()) ::
          {project_config(), local_settings()}
  def migrate_enable_all_project_mcp_servers_to_settings(project_config, local_settings) do
    has_enable_all = Map.has_key?(project_config, "enableAllProjectMcpServers")
    enabled_servers = Map.get(project_config, "enabledMcpjsonServers", [])
    disabled_servers = Map.get(project_config, "disabledMcpjsonServers", [])
    has_enabled = is_list(enabled_servers) and enabled_servers != []
    has_disabled = is_list(disabled_servers) and disabled_servers != []

    if not has_enable_all and not has_enabled and not has_disabled do
      {project_config, local_settings}
    else
      {new_settings, fields_removed} =
        maybe_migrate_enable_all(
          project_config,
          local_settings,
          has_enable_all,
          []
        )

      {new_settings, fields_removed} =
        maybe_migrate_server_list(
          project_config,
          new_settings,
          has_enabled,
          "enabledMcpjsonServers",
          fields_removed
        )

      {new_settings, fields_removed} =
        maybe_migrate_server_list(
          project_config,
          new_settings,
          has_disabled,
          "disabledMcpjsonServers",
          fields_removed
        )

      new_project = Map.drop(project_config, fields_removed)

      Logger.debug(
        "[migrations] migrate_enable_all_project_mcp_servers_to_settings: migrated #{length(fields_removed)} field(s)"
      )

      {new_project, new_settings}
    end
  end

  defp maybe_migrate_enable_all(project_config, settings, true, fields) do
    current_in_settings = Map.get(settings, "enableAllProjectMcpServers")

    new_settings =
      if current_in_settings == nil do
        Map.put(settings, "enableAllProjectMcpServers",
          Map.get(project_config, "enableAllProjectMcpServers"))
      else
        settings
      end

    {new_settings, fields ++ ["enableAllProjectMcpServers"]}
  end

  defp maybe_migrate_enable_all(_project_config, settings, false, fields), do: {settings, fields}

  defp maybe_migrate_server_list(project_config, settings, true, key, fields) do
    project_list = Map.get(project_config, key, [])
    existing = Map.get(settings, key, [])
    merged = (existing ++ project_list) |> Enum.uniq()
    {Map.put(settings, key, merged), fields ++ [key]}
  end

  defp maybe_migrate_server_list(_project_config, settings, false, _key, fields),
    do: {settings, fields}

  # ---------------------------------------------------------------------------
  # migrateFennecToOpus
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Remap removed `fennec-*` model aliases to their Opus 4.6 equivalents.

  - `fennec-latest[1m]` -> `opus[1m]`
  - `fennec-latest` -> `opus`
  - `fennec-fast-latest` -> `opus[1m]` + `fastMode: true`
  - `opus-4-5-fast` -> `opus[1m]` + `fastMode: true`

  Only applies when `user_type == "ant"`. Only touches user settings.

  Returns updated `user_settings`.
  """
  @spec migrate_fennec_to_opus(user_settings(), String.t()) :: user_settings()
  def migrate_fennec_to_opus(user_settings, user_type \\ "external")

  def migrate_fennec_to_opus(user_settings, user_type) when user_type != "ant",
    do: user_settings

  def migrate_fennec_to_opus(user_settings, "ant") do
    model = Map.get(user_settings, "model", "")

    cond do
      is_binary(model) and String.starts_with?(model, "fennec-latest[1m]") ->
        Logger.debug("[migrations] migrate_fennec_to_opus: fennec-latest[1m] -> opus[1m]")
        Map.put(user_settings, "model", "opus[1m]")

      is_binary(model) and String.starts_with?(model, "fennec-latest") ->
        Logger.debug("[migrations] migrate_fennec_to_opus: fennec-latest -> opus")
        Map.put(user_settings, "model", "opus")

      is_binary(model) and
          (String.starts_with?(model, "fennec-fast-latest") or
             String.starts_with?(model, "opus-4-5-fast")) ->
        Logger.debug("[migrations] migrate_fennec_to_opus: #{model} -> opus[1m] + fastMode")

        user_settings
        |> Map.put("model", "opus[1m]")
        |> Map.put("fastMode", true)

      true ->
        user_settings
    end
  end

  # ---------------------------------------------------------------------------
  # migrateLegacyOpusToCurrent
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Migrate explicit Opus 4.0/4.1 model strings to the `"opus"` alias.

  Affected model strings:
  - `claude-opus-4-20250514`
  - `claude-opus-4-1-20250805`
  - `claude-opus-4-0`
  - `claude-opus-4-1`

  Only applies when `api_provider == "firstParty"` and legacy remap is enabled
  (`legacy_remap_enabled`). Sets `legacyOpusMigrationTimestamp` in global config
  to allow the REPL to show a one-time notification.

  Returns `{updated_global_config, updated_user_settings}`.
  """
  @spec migrate_legacy_opus_to_current(
          global_config(),
          user_settings(),
          String.t(),
          boolean()
        ) :: {global_config(), user_settings()}
  def migrate_legacy_opus_to_current(
        global_config,
        user_settings,
        api_provider \\ "firstParty",
        legacy_remap_enabled \\ true
      )

  def migrate_legacy_opus_to_current(config, settings, provider, _remap)
      when provider != "firstParty",
      do: {config, settings}

  def migrate_legacy_opus_to_current(config, settings, _provider, false),
    do: {config, settings}

  def migrate_legacy_opus_to_current(global_config, user_settings, "firstParty", true) do
    model = Map.get(user_settings, "model")

    legacy_models = [
      "claude-opus-4-20250514",
      "claude-opus-4-1-20250805",
      "claude-opus-4-0",
      "claude-opus-4-1"
    ]

    if model in legacy_models do
      new_settings = Map.put(user_settings, "model", "opus")
      new_config = Map.put(global_config, "legacyOpusMigrationTimestamp", now_ms())
      Logger.debug("[migrations] migrate_legacy_opus_to_current: #{model} -> opus")
      {new_config, new_settings}
    else
      {global_config, user_settings}
    end
  end

  # ---------------------------------------------------------------------------
  # migrateOpusToOpus1m
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Migrate `"opus"` to `"opus[1m]"` for eligible Max/Team Premium subscribers.

  Skipped when:
  - `opus1m_merge_enabled` is false
  - `user_settings["model"]` is not exactly `"opus"`

  `default_model` is what `parse_user_specified_model("opus[1m]")` resolves to
  for this user. When the result would equal the default, the model key is
  cleared (nil) rather than redundantly set to `"opus[1m]"`.

  Returns updated `user_settings`.
  """
  @spec migrate_opus_to_opus1m(user_settings(), boolean(), boolean()) :: user_settings()
  def migrate_opus_to_opus1m(
        user_settings,
        opus1m_merge_enabled \\ false,
        opus1m_equals_default \\ false
      )

  def migrate_opus_to_opus1m(settings, false, _), do: settings

  def migrate_opus_to_opus1m(user_settings, true, opus1m_equals_default) do
    model = Map.get(user_settings, "model")

    if model != "opus" do
      user_settings
    else
      migrated = if opus1m_equals_default, do: nil, else: "opus[1m]"
      Logger.debug("[migrations] migrate_opus_to_opus1m: opus -> #{inspect(migrated)}")

      if migrated == nil do
        Map.delete(user_settings, "model")
      else
        Map.put(user_settings, "model", migrated)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # migrateReplBridgeEnabledToRemoteControlAtStartup
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Rename `replBridgeEnabled` config key to `remoteControlAtStartup`.

  Idempotent — only acts when old key exists and new key is absent.

  Returns updated `global_config`.
  """
  @spec migrate_repl_bridge_enabled_to_remote_control_at_startup(global_config()) ::
          global_config()
  def migrate_repl_bridge_enabled_to_remote_control_at_startup(global_config) do
    old_value = Map.get(global_config, "replBridgeEnabled")
    new_key_set = Map.has_key?(global_config, "remoteControlAtStartup")

    if old_value == nil or new_key_set do
      global_config
    else
      Logger.debug(
        "[migrations] migrate_repl_bridge_enabled_to_remote_control_at_startup: #{old_value}"
      )

      global_config
      |> Map.delete("replBridgeEnabled")
      |> Map.put("remoteControlAtStartup", !!old_value)
    end
  end

  # ---------------------------------------------------------------------------
  # migrateSonnet1mToSonnet45
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Pin `"sonnet[1m]"` users to the explicit Sonnet 4.5 model string.

  The `"sonnet"` alias now resolves to Sonnet 4.6, so users who previously had
  `"sonnet[1m]"` (targeting Sonnet 4.5 with 1M context) need to be pinned to
  `"sonnet-4-5-20250929[1m]"`.

  Tracks completion via `sonnet1m45MigrationComplete` in global config. Also
  accepts an optional `in_memory_override` and returns its potentially-updated
  value alongside the config/settings pair.

  Returns `{updated_global_config, updated_user_settings, updated_override}`.
  """
  @spec migrate_sonnet1m_to_sonnet45(
          global_config(),
          user_settings(),
          String.t() | nil
        ) :: {global_config(), user_settings(), String.t() | nil}
  def migrate_sonnet1m_to_sonnet45(
        global_config,
        user_settings,
        in_memory_override \\ nil
      ) do
    if Map.get(global_config, "sonnet1m45MigrationComplete", false) do
      {global_config, user_settings, in_memory_override}
    else
      model = Map.get(user_settings, "model")

      new_settings =
        if model == "sonnet[1m]" do
          Logger.debug("[migrations] migrate_sonnet1m_to_sonnet45: pinning to explicit 4.5")
          Map.put(user_settings, "model", "sonnet-4-5-20250929[1m]")
        else
          user_settings
        end

      new_override =
        if in_memory_override == "sonnet[1m]", do: "sonnet-4-5-20250929[1m]", else: in_memory_override

      new_config = Map.put(global_config, "sonnet1m45MigrationComplete", true)
      {new_config, new_settings, new_override}
    end
  end

  # ---------------------------------------------------------------------------
  # migrateSonnet45ToSonnet46
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Migrate explicit Sonnet 4.5 model strings back to `"sonnet"` alias.

  Applies to Pro, Max, and Team Premium first-party subscribers. Affected
  model strings:
  - `claude-sonnet-4-5-20250929`
  - `claude-sonnet-4-5-20250929[1m]`
  - `sonnet-4-5-20250929`
  - `sonnet-4-5-20250929[1m]`

  Sets `sonnet45To46MigrationTimestamp` in global config for new-user detection
  (skipped when `num_startups <= 1`).

  Returns `{updated_global_config, updated_user_settings}`.
  """
  @spec migrate_sonnet45_to_sonnet46(
          global_config(),
          user_settings(),
          String.t(),
          boolean()
        ) :: {global_config(), user_settings()}
  def migrate_sonnet45_to_sonnet46(
        global_config,
        user_settings,
        api_provider \\ "firstParty",
        is_eligible_subscriber \\ false
      )

  def migrate_sonnet45_to_sonnet46(config, settings, provider, _eligible)
      when provider != "firstParty",
      do: {config, settings}

  def migrate_sonnet45_to_sonnet46(config, settings, _provider, false), do: {config, settings}

  def migrate_sonnet45_to_sonnet46(global_config, user_settings, "firstParty", true) do
    model = Map.get(user_settings, "model")

    sonnet45_models = [
      "claude-sonnet-4-5-20250929",
      "claude-sonnet-4-5-20250929[1m]",
      "sonnet-4-5-20250929",
      "sonnet-4-5-20250929[1m]"
    ]

    if model not in sonnet45_models do
      {global_config, user_settings}
    else
      has_1m = String.ends_with?(model, "[1m]")
      new_model = if has_1m, do: "sonnet[1m]", else: "sonnet"

      new_settings = Map.put(user_settings, "model", new_model)
      num_startups = Map.get(global_config, "numStartups", 1)

      new_config =
        if num_startups > 1 do
          Map.put(global_config, "sonnet45To46MigrationTimestamp", now_ms())
        else
          global_config
        end

      Logger.debug("[migrations] migrate_sonnet45_to_sonnet46: #{model} -> #{new_model}")
      {new_config, new_settings}
    end
  end

  # ---------------------------------------------------------------------------
  # resetAutoModeOptInForDefaultOffer
  # ---------------------------------------------------------------------------

  @doc """
  One-shot migration: clear `skipAutoPermissionPrompt` for users who accepted
  the old two-option auto-mode dialog but don't have auto as their default mode.

  Only runs when `transcript_classifier_enabled` is true and
  `auto_mode_state == "enabled"`. The guard flag
  `hasResetAutoModeOptInForDefaultOffer` prevents re-runs.

  Returns `{updated_global_config, updated_user_settings}`.
  """
  @spec reset_auto_mode_opt_in_for_default_offer(
          global_config(),
          user_settings(),
          boolean(),
          String.t()
        ) :: {global_config(), user_settings()}
  def reset_auto_mode_opt_in_for_default_offer(
        global_config,
        user_settings,
        transcript_classifier_enabled \\ false,
        auto_mode_state \\ "disabled"
      )

  def reset_auto_mode_opt_in_for_default_offer(config, settings, false, _), do: {config, settings}

  def reset_auto_mode_opt_in_for_default_offer(global_config, user_settings, true, auto_mode_state) do
    already_done = Map.get(global_config, "hasResetAutoModeOptInForDefaultOffer", false)
    enabled = auto_mode_state == "enabled"

    if already_done or not enabled do
      {global_config, user_settings}
    else
      default_mode = get_in(user_settings, ["permissions", "defaultMode"])
      should_reset =
        Map.get(user_settings, "skipAutoPermissionPrompt", false) and
          default_mode != "auto"

      new_settings =
        if should_reset do
          Logger.debug("[migrations] reset_auto_mode_opt_in_for_default_offer: clearing skipAutoPermissionPrompt")
          Map.delete(user_settings, "skipAutoPermissionPrompt")
        else
          user_settings
        end

      new_config = Map.put(global_config, "hasResetAutoModeOptInForDefaultOffer", true)
      {new_config, new_settings}
    end
  end

  # ---------------------------------------------------------------------------
  # resetProToOpusDefault
  # ---------------------------------------------------------------------------

  @doc """
  Migration: Record the Pro -> Opus 4.5 default promotion for first-party Pro subscribers.

  Sets `opusProMigrationTimestamp` in global config when the user is a first-party
  Pro subscriber without a custom model setting. This allows the REPL to display a
  one-time notification about the model change.

  Always marks `opusProMigrationComplete: true` regardless of subscriber status.

  Returns updated `global_config`.
  """
  @spec reset_pro_to_opus_default(
          global_config(),
          user_settings(),
          String.t(),
          boolean()
        ) :: global_config()
  def reset_pro_to_opus_default(
        global_config,
        user_settings,
        api_provider \\ "firstParty",
        is_pro_subscriber \\ false
      ) do
    if Map.get(global_config, "opusProMigrationComplete", false) do
      global_config
    else
      if api_provider != "firstParty" or not is_pro_subscriber do
        # Mark done, but no notification
        Logger.debug("[migrations] reset_pro_to_opus_default: skipped (not firstParty Pro)")
        Map.put(global_config, "opusProMigrationComplete", true)
      else
        has_custom_model = Map.has_key?(user_settings, "model")

        if not has_custom_model do
          Logger.debug("[migrations] reset_pro_to_opus_default: setting migration timestamp")
          global_config
          |> Map.put("opusProMigrationComplete", true)
          |> Map.put("opusProMigrationTimestamp", now_ms())
        else
          Logger.debug("[migrations] reset_pro_to_opus_default: user has custom model, no notification")
          Map.put(global_config, "opusProMigrationComplete", true)
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # run_all/1 — convenience entry point
  # ---------------------------------------------------------------------------

  @doc """
  Run all migrations in order and return updated config, settings, and project config.

  Accepts a context map with the following keys:

      %{
        global_config: map(),
        user_settings: map(),
        local_settings: map(),
        project_config: map(),
        user_type: "ant" | "external",
        api_provider: "firstParty" | "thirdParty",
        subscription_tier: "pro" | "max" | "teamPremium" | nil,
        legacy_remap_enabled: boolean(),
        opus1m_merge_enabled: boolean(),
        opus1m_equals_default: boolean(),
        transcript_classifier_enabled: boolean(),
        auto_mode_state: "enabled" | "opt-in" | "disabled",
        in_memory_model_override: String.t() | nil
      }

  Returns updated context map with the same keys.
  """
  @spec run_all(map()) :: map()
  def run_all(ctx) do
    global = Map.get(ctx, :global_config, %{})
    user = Map.get(ctx, :user_settings, %{})
    local = Map.get(ctx, :local_settings, %{})
    project = Map.get(ctx, :project_config, %{})
    user_type = Map.get(ctx, :user_type, "external")
    api_provider = Map.get(ctx, :api_provider, "firstParty")
    sub_tier = Map.get(ctx, :subscription_tier)
    legacy_remap = Map.get(ctx, :legacy_remap_enabled, false)
    opus1m_merge = Map.get(ctx, :opus1m_merge_enabled, false)
    opus1m_eq_default = Map.get(ctx, :opus1m_equals_default, false)
    tc_enabled = Map.get(ctx, :transcript_classifier_enabled, false)
    auto_mode = Map.get(ctx, :auto_mode_state, "disabled")
    override = Map.get(ctx, :in_memory_model_override)

    is_eligible_subscriber = sub_tier in ["pro", "max", "teamPremium"]
    is_pro = sub_tier == "pro"

    # Run all migrations in order, threading state through
    {global, user} = migrate_auto_updates_to_settings(global, user)
    {global, user} = migrate_bypass_permissions_accepted_to_settings(global, user)
    {project, local} = migrate_enable_all_project_mcp_servers_to_settings(project, local)
    user = migrate_fennec_to_opus(user, user_type)
    {global, user} = migrate_legacy_opus_to_current(global, user, api_provider, legacy_remap)
    user = migrate_opus_to_opus1m(user, opus1m_merge, opus1m_eq_default)
    global = migrate_repl_bridge_enabled_to_remote_control_at_startup(global)
    {global, user, override} = migrate_sonnet1m_to_sonnet45(global, user, override)
    {global, user} = migrate_sonnet45_to_sonnet46(global, user, api_provider, is_eligible_subscriber)
    {global, user} = reset_auto_mode_opt_in_for_default_offer(global, user, tc_enabled, auto_mode)
    global = reset_pro_to_opus_default(global, user, api_provider, is_pro)

    ctx
    |> Map.put(:global_config, global)
    |> Map.put(:user_settings, user)
    |> Map.put(:local_settings, local)
    |> Map.put(:project_config, project)
    |> Map.put(:in_memory_model_override, override)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp now_ms, do: System.system_time(:millisecond)
end
