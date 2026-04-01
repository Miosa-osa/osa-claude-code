defmodule ClaudeCode.State.OnChangeAppState do
  @moduledoc """
  Side-effect handler called whenever `AppState` transitions.

  This module is the single choke-point for reacting to state changes —
  analogous to the `onChangeAppState` callback passed to `createStore` in the
  TypeScript source. Any state-change side effect that was previously scattered
  across mutation sites should live here.

  Ported from: src/state/onChangeAppState.ts
  """

  alias ClaudeCode.State.AppState
  require Logger

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Called by `ClaudeCode.State.Store` after every state transition.

  Compares `old_state` and `new_state` and fires the appropriate side effects:

  - **Permission mode** — notifies external clients (CCR/SDK) when the
    externally-visible mode changes.
  - **Main loop model** — persists or clears the model override in settings and
    the bootstrap state layer.
  - **Expanded view** — persists `showExpandedTodos` / `showSpinnerTree` to the
    global config for backwards-compat.
  - **Verbose** — persists the `verbose` flag to global config.
  - **Tungsten panel** — persists the panel-visibility toggle (ant-only).
  - **Settings** — clears auth caches and re-applies environment variables when
    the `settings` field changes.
  """
  @spec on_change(AppState.t(), AppState.t()) :: :ok
  def on_change(%AppState{} = new_state, %AppState{} = old_state) do
    handle_permission_mode_change(new_state, old_state)
    handle_main_loop_model_change(new_state, old_state)
    handle_expanded_view_change(new_state, old_state)
    handle_verbose_change(new_state, old_state)
    handle_tungsten_panel_change(new_state, old_state)
    handle_settings_change(new_state, old_state)
    :ok
  end

  @doc """
  Reconstructs the subset of `AppState` carried by `SessionExternalMetadata`
  back into an `AppState` updater function.

  Inverse of the push that serialises state to external metadata — used when
  a worker restarts and needs to restore mode from the metadata it receives.
  """
  @spec external_metadata_to_app_state(map()) :: (AppState.t() -> AppState.t())
  def external_metadata_to_app_state(metadata) do
    fn prev ->
      prev
      |> maybe_restore_permission_mode(metadata)
      |> maybe_restore_ultraplan_mode(metadata)
    end
  end

  # ── Private: permission mode ────────────────────────────────────────────

  defp handle_permission_mode_change(new_state, old_state) do
    prev_mode = get_in(old_state, [Access.key(:tool_permission_context), :mode])
    new_mode = get_in(new_state, [Access.key(:tool_permission_context), :mode])

    if prev_mode != new_mode do
      prev_external = to_external_permission_mode(prev_mode)
      new_external = to_external_permission_mode(new_mode)

      if prev_external != new_external do
        is_ultraplan =
          if new_external == :plan and
               Map.get(new_state, :is_ultraplan_mode) and
               not Map.get(old_state, :is_ultraplan_mode, false) do
            true
          else
            nil
          end

        notify_session_metadata_changed(%{
          permission_mode: new_external,
          is_ultraplan_mode: is_ultraplan
        })
      end

      notify_permission_mode_changed(new_mode)
    end
  end

  # ── Private: main loop model ────────────────────────────────────────────

  defp handle_main_loop_model_change(new_state, old_state) do
    old_model = Map.get(old_state, :main_loop_model)
    new_model = Map.get(new_state, :main_loop_model)

    cond do
      new_model == old_model ->
        :noop

      is_nil(new_model) ->
        Logger.debug("[OnChangeAppState] clearing main_loop_model override")
        update_settings_for_source(:user_settings, %{model: nil})
        set_main_loop_model_override(nil)

      true ->
        Logger.debug("[OnChangeAppState] setting main_loop_model=#{new_model}")
        update_settings_for_source(:user_settings, %{model: new_model})
        set_main_loop_model_override(new_model)
    end
  end

  # ── Private: expanded view ──────────────────────────────────────────────

  defp handle_expanded_view_change(new_state, old_state) do
    old_view = Map.get(old_state, :expanded_view)
    new_view = Map.get(new_state, :expanded_view)

    if new_view != old_view do
      show_expanded_todos = new_view == "tasks"
      show_spinner_tree = new_view == "teammates"
      save_global_config(%{show_expanded_todos: show_expanded_todos, show_spinner_tree: show_spinner_tree})
    end
  end

  # ── Private: verbose ────────────────────────────────────────────────────

  defp handle_verbose_change(new_state, old_state) do
    old_verbose = Map.get(old_state, :verbose)
    new_verbose = Map.get(new_state, :verbose)

    if new_verbose != old_verbose do
      save_global_config(%{verbose: new_verbose})
    end
  end

  # ── Private: tungsten panel (ant-only) ─────────────────────────────────

  defp handle_tungsten_panel_change(new_state, old_state) do
    if System.get_env("USER_TYPE") == "ant" do
      old_val = Map.get(old_state, :tungsten_panel_visible)
      new_val = Map.get(new_state, :tungsten_panel_visible)

      if not is_nil(new_val) and new_val != old_val do
        save_global_config(%{tungsten_panel_visible: new_val})
      end
    end
  end

  # ── Private: settings ───────────────────────────────────────────────────

  defp handle_settings_change(new_state, old_state) do
    old_settings = Map.get(old_state, :settings)
    new_settings = Map.get(new_state, :settings)

    if new_settings != old_settings do
      clear_auth_caches()

      old_env = old_settings && Map.get(old_settings, :env)
      new_env = new_settings && Map.get(new_settings, :env)

      if new_env != old_env do
        apply_config_environment_variables()
      end
    end
  end

  # ── Private: metadata restore helpers ──────────────────────────────────

  defp maybe_restore_permission_mode(prev, metadata) do
    case Map.get(metadata, :permission_mode) do
      mode when is_atom(mode) or is_binary(mode) ->
        parsed = permission_mode_from_string(to_string(mode))

        %{prev | tool_permission_context: Map.put(prev.tool_permission_context, :mode, parsed)}

      _ ->
        prev
    end
  end

  defp maybe_restore_ultraplan_mode(prev, metadata) do
    case Map.get(metadata, :is_ultraplan_mode) do
      val when is_boolean(val) -> %{prev | is_ultraplan_mode: val}
      _ -> prev
    end
  end

  # ── Stubs for external integrations ────────────────────────────────────
  # In production these delegate to the real implementations in their
  # respective modules. They are broken out here so the logic is testable
  # without those dependencies.

  defp notify_session_metadata_changed(metadata) do
    Logger.debug("[OnChangeAppState] session metadata changed: #{inspect(metadata)}")

    case :erlang.function_exported(ClaudeCode.SessionState, :notify_session_metadata_changed, 1) do
      true -> apply(ClaudeCode.SessionState, :notify_session_metadata_changed, [metadata])
      false -> :noop
    end
  end

  defp notify_permission_mode_changed(mode) do
    Logger.debug("[OnChangeAppState] permission mode changed: #{inspect(mode)}")

    case :erlang.function_exported(ClaudeCode.SessionState, :notify_permission_mode_changed, 1) do
      true -> apply(ClaudeCode.SessionState, :notify_permission_mode_changed, [mode])
      false -> :noop
    end
  end

  defp update_settings_for_source(source, changes) do
    Logger.debug("[OnChangeAppState] update_settings source=#{source} changes=#{inspect(changes)}")

    case :erlang.function_exported(ClaudeCode.Settings, :update_settings_for_source, 2) do
      true -> apply(ClaudeCode.Settings, :update_settings_for_source, [source, changes])
      false -> :noop
    end
  end

  defp set_main_loop_model_override(model) do
    Logger.debug("[OnChangeAppState] set_main_loop_model_override=#{inspect(model)}")

    case :erlang.function_exported(ClaudeCode.Bootstrap.State, :set_main_loop_model_override, 1) do
      true -> apply(ClaudeCode.Bootstrap.State, :set_main_loop_model_override, [model])
      false -> :noop
    end
  end

  defp save_global_config(changes) do
    Logger.debug("[OnChangeAppState] save_global_config changes=#{inspect(changes)}")

    case :erlang.function_exported(ClaudeCode.Config, :save_global_config, 1) do
      true -> apply(ClaudeCode.Config, :save_global_config, [changes])
      false -> :noop
    end
  end

  defp clear_auth_caches do
    Logger.debug("[OnChangeAppState] clearing auth caches")

    for mod <- [ClaudeCode.Auth] do
      for fun <- [:clear_api_key_helper_cache, :clear_aws_credentials_cache, :clear_gcp_credentials_cache] do
        if :erlang.function_exported(mod, fun, 0) do
          apply(mod, fun, [])
        end
      end
    end
  end

  defp apply_config_environment_variables do
    Logger.debug("[OnChangeAppState] re-applying managed env vars")

    case :erlang.function_exported(ClaudeCode.ManagedEnv, :apply_config_environment_variables, 0) do
      true -> apply(ClaudeCode.ManagedEnv, :apply_config_environment_variables, [])
      false -> :noop
    end
  end

  # ── Permission mode helpers ─────────────────────────────────────────────

  defp to_external_permission_mode(:default), do: :default
  defp to_external_permission_mode(:plan), do: :plan
  defp to_external_permission_mode(:accept_edits), do: :accept_edits
  defp to_external_permission_mode(:bypass_permissions), do: :bypass_permissions
  defp to_external_permission_mode(:dont_ask), do: :dont_ask
  # internal-only modes that externalize as :default
  defp to_external_permission_mode(:bubble), do: :default
  defp to_external_permission_mode(:ungated_auto), do: :default
  defp to_external_permission_mode(_), do: :default

  defp permission_mode_from_string("default"), do: :default
  defp permission_mode_from_string("plan"), do: :plan
  defp permission_mode_from_string("accept_edits"), do: :accept_edits
  defp permission_mode_from_string("bypass_permissions"), do: :bypass_permissions
  defp permission_mode_from_string("dont_ask"), do: :dont_ask
  defp permission_mode_from_string(_), do: :default
end
