defmodule ClaudeCode.Utils.Settings.Settings do
  @moduledoc """
  Core settings loading, merging, and writing logic.

  Mirrors `settings.ts` — the main entry point for reading Claude Code settings
  from all sources and writing back to editable sources.

  Settings are merged from lowest to highest priority:
    userSettings → projectSettings → localSettings → flagSettings → policySettings

  Session-level caching avoids repeated disk I/O.  The cache is invalidated
  whenever a settings file changes (via `ChangeDetector`) or a programmatic
  write occurs.
  """

  require Logger

  alias ClaudeCode.Utils.Settings.Constants
  alias ClaudeCode.Utils.Settings.InternalWrites
  alias ClaudeCode.Utils.Settings.ManagedPath
  alias ClaudeCode.Utils.Settings.Mdm.Settings, as: MdmSettings
  alias ClaudeCode.Utils.Settings.SettingsCache
  alias ClaudeCode.Utils.Settings.Types
  alias ClaudeCode.Utils.Settings.Validation

  @type setting_source :: Constants.setting_source()
  @type editable_setting_source :: Constants.editable_setting_source()
  @type settings_json :: map()
  @type validation_error :: map()
  @type settings_with_errors :: %{settings: settings_json(), errors: [validation_error()]}

  # ---------------------------------------------------------------------------
  # File paths
  # ---------------------------------------------------------------------------

  @doc "Return the absolute path to the managed settings file."
  @spec get_managed_settings_file_path() :: String.t()
  def get_managed_settings_file_path do
    Path.join(ManagedPath.get_managed_file_path(), "managed-settings.json")
  end

  @doc "Return the root directory associated with a given settings source."
  @spec get_settings_root_path_for_source(setting_source()) :: String.t()
  def get_settings_root_path_for_source(:user_settings) do
    ClaudeCode.Utils.EnvUtils.get_claude_config_home_dir() |> Path.expand()
  end

  def get_settings_root_path_for_source(source)
      when source in [:policy_settings, :project_settings, :local_settings] do
    ClaudeCode.Bootstrap.State.get_original_cwd() |> Path.expand()
  end

  def get_settings_root_path_for_source(:flag_settings) do
    case ClaudeCode.Bootstrap.State.get_flag_settings_path() do
      nil -> ClaudeCode.Bootstrap.State.get_original_cwd() |> Path.expand()
      path -> path |> Path.expand() |> Path.dirname()
    end
  end

  @doc "Return the absolute file path for a settings source, or `nil` if not applicable."
  @spec get_settings_file_path_for_source(setting_source()) :: String.t() | nil
  def get_settings_file_path_for_source(:user_settings) do
    filename = user_settings_filename()
    Path.join(get_settings_root_path_for_source(:user_settings), filename)
  end

  def get_settings_file_path_for_source(source)
      when source in [:project_settings, :local_settings] do
    Path.join(
      get_settings_root_path_for_source(source),
      get_relative_settings_file_path_for_source(source)
    )
  end

  def get_settings_file_path_for_source(:policy_settings) do
    get_managed_settings_file_path()
  end

  def get_settings_file_path_for_source(:flag_settings) do
    ClaudeCode.Bootstrap.State.get_flag_settings_path()
  end

  @doc "Return the relative path (from project root) for a project/local settings file."
  @spec get_relative_settings_file_path_for_source(:project_settings | :local_settings) ::
          String.t()
  def get_relative_settings_file_path_for_source(:project_settings),
    do: Path.join(".claude", "settings.json")

  def get_relative_settings_file_path_for_source(:local_settings),
    do: Path.join(".claude", "settings.local.json")

  # ---------------------------------------------------------------------------
  # Settings loading
  # ---------------------------------------------------------------------------

  @doc """
  Parse a settings file at `path`.

  Results are cached by path; clones are returned to prevent callers from
  mutating the cached entry.
  """
  @spec parse_settings_file(String.t()) :: %{settings: settings_json() | nil, errors: [validation_error()]}
  def parse_settings_file(path) do
    case SettingsCache.get_cached_parsed_file(path) do
      nil ->
        result = parse_settings_file_uncached(path)
        SettingsCache.set_cached_parsed_file(path, result)
        result

      cached ->
        cached
    end
  end

  defp parse_settings_file_uncached(path) do
    real_path = resolve_path(path)

    case File.read(real_path) do
      {:error, _} ->
        %{settings: nil, errors: []}

      {:ok, content} ->
        content = String.trim(content)

        if content == "" do
          %{settings: %{}, errors: []}
        else
          case Jason.decode(content) do
            {:error, reason} ->
              Logger.debug("Settings parse error at #{path}: #{Exception.message(reason)}")
              %{settings: nil, errors: []}

            {:ok, data} ->
              {filtered_data, rule_warnings} =
                Validation.filter_invalid_permission_rules(data, path)

              case Validation.validate_settings(filtered_data) do
                {:ok, settings} ->
                  %{settings: settings, errors: rule_warnings}

                {:error, errors} ->
                  errors_with_file = Enum.map(errors, &Map.put(&1, :file, path))
                  %{settings: nil, errors: rule_warnings ++ errors_with_file}
              end
          end
        end
    end
  end

  @doc """
  Load and merge the file-based managed settings:
  `managed-settings.json` (base) followed by `managed-settings.d/*.json`
  sorted alphabetically (drop-ins win over base).
  """
  @spec load_managed_file_settings() :: %{settings: settings_json() | nil, errors: [validation_error()]}
  def load_managed_file_settings do
    errors = []
    base_path = get_managed_settings_file_path()
    %{settings: base_settings, errors: base_errors} = parse_settings_file(base_path)
    errors = errors ++ base_errors

    {merged, found, errors} =
      if base_settings && map_size(base_settings) > 0 do
        {base_settings, true, errors}
      else
        {%{}, false, errors}
      end

    drop_in_dir = ManagedPath.get_managed_settings_drop_in_dir()

    {merged, found, errors} =
      case File.ls(drop_in_dir) do
        {:error, _} ->
          {merged, found, errors}

        {:ok, entries} ->
          json_entries =
            entries
            |> Enum.filter(&(String.ends_with?(&1, ".json") and not String.starts_with?(&1, ".")))
            |> Enum.sort()

          Enum.reduce(json_entries, {merged, found, errors}, fn name, {m, f, e} ->
            path = Path.join(drop_in_dir, name)
            %{settings: s, errors: errs} = parse_settings_file(path)
            e2 = e ++ errs

            if s && map_size(s) > 0 do
              {settings_merge(m, s), true, e2}
            else
              {m, f, e2}
            end
          end)
      end

    %{settings: (if found, do: merged, else: nil), errors: errors}
  end

  @doc "Check which managed-settings sources are present on disk."
  @spec get_managed_file_settings_presence() :: %{has_base: boolean(), has_drop_ins: boolean()}
  def get_managed_file_settings_presence do
    %{settings: base} = parse_settings_file(get_managed_settings_file_path())
    has_base = is_map(base) && map_size(base) > 0

    drop_in_dir = ManagedPath.get_managed_settings_drop_in_dir()

    has_drop_ins =
      case File.ls(drop_in_dir) do
        {:error, _} ->
          false

        {:ok, entries} ->
          Enum.any?(entries, fn name ->
            String.ends_with?(name, ".json") and not String.starts_with?(name, ".")
          end)
      end

    %{has_base: has_base, has_drop_ins: has_drop_ins}
  end

  @doc "Get settings for a specific source, using the per-source cache."
  @spec get_settings_for_source(setting_source()) :: settings_json() | nil
  def get_settings_for_source(source) do
    case SettingsCache.get_cached_settings_for_source(source) do
      :miss ->
        result = get_settings_for_source_uncached(source)
        SettingsCache.set_cached_settings_for_source(source, result)
        result

      {:ok, cached} ->
        cached
    end
  end

  defp get_settings_for_source_uncached(:policy_settings) do
    # First source wins: remote > HKLM/plist > file > HKCU
    remote = get_remote_managed_settings()

    cond do
      remote && map_size(remote) > 0 ->
        remote

      true ->
        mdm = MdmSettings.get_mdm_settings()

        if map_size(mdm.settings) > 0 do
          mdm.settings
        else
          %{settings: file_settings} = load_managed_file_settings()

          if file_settings do
            file_settings
          else
            hkcu = MdmSettings.get_hkcu_settings()

            if map_size(hkcu.settings) > 0 do
              hkcu.settings
            else
              nil
            end
          end
        end
    end
  end

  defp get_settings_for_source_uncached(:flag_settings) do
    file_settings =
      case get_settings_file_path_for_source(:flag_settings) do
        nil -> nil
        path -> parse_settings_file(path).settings
      end

    inline = ClaudeCode.Bootstrap.State.get_flag_settings_inline()

    if inline do
      case Validation.validate_settings(inline) do
        {:ok, parsed} ->
          settings_merge(file_settings || %{}, parsed)

        {:error, _} ->
          file_settings
      end
    else
      file_settings
    end
  end

  defp get_settings_for_source_uncached(source) do
    path = get_settings_file_path_for_source(source)
    if path, do: parse_settings_file(path).settings, else: nil
  end

  @doc "Return the origin of the highest-priority active policy settings source."
  @spec get_policy_settings_origin() :: :remote | :plist | :hklm | :file | :hkcu | nil
  def get_policy_settings_origin do
    remote = get_remote_managed_settings()

    cond do
      remote && map_size(remote) > 0 ->
        :remote

      true ->
        mdm = MdmSettings.get_mdm_settings()

        if map_size(mdm.settings) > 0 do
          case ClaudeCode.Utils.Platform.get_platform() do
            :macos -> :plist
            _ -> :hklm
          end
        else
          %{settings: file_settings} = load_managed_file_settings()

          if file_settings do
            :file
          else
            hkcu = MdmSettings.get_hkcu_settings()

            if map_size(hkcu.settings) > 0 do
              :hkcu
            else
              nil
            end
          end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Write
  # ---------------------------------------------------------------------------

  @doc """
  Merge `new_settings` into the persisted settings for `source`.

  * Arrays are **replaced** (not merged) — caller computes the desired final list.
  * A value of `nil` for a key deletes it.
  * Skips policy/flag sources (read-only).

  Returns `{:ok}` or `{:error, reason}`.
  """
  @spec update_settings_for_source(editable_setting_source(), settings_json()) ::
          {:ok} | {:error, String.t()}
  def update_settings_for_source(source, new_settings)
      when source in [:policy_settings, :flag_settings] do
    _ = {source, new_settings}
    {:ok}
  end

  def update_settings_for_source(source, new_settings) do
    file_path = get_settings_file_path_for_source(source)

    if is_nil(file_path) do
      {:ok}
    else
      dir = Path.dirname(file_path)
      File.mkdir_p(dir)

      existing = get_settings_for_source_uncached(source)

      # If existing is nil due to validation failure, try raw JSON parse
      existing =
        if is_nil(existing) do
          try_read_raw_settings(file_path)
        else
          existing
        end

      updated = update_merge(existing || %{}, new_settings)
      content = Jason.encode!(updated, pretty: true) <> "\n"

      InternalWrites.mark_internal_write(file_path)

      case File.write(file_path, content) do
        :ok ->
          SettingsCache.reset_settings_cache()

          if source == :local_settings do
            add_to_gitignore(file_path)
          end

          {:ok}

        {:error, reason} ->
          msg = "Failed to write settings to #{file_path}: #{inspect(reason)}"
          Logger.error(msg)
          {:error, msg}
      end
    end
  end

  defp try_read_raw_settings(file_path) do
    case File.read(file_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} when is_map(data) -> data
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp update_merge(base, overrides) do
    Map.merge(base, overrides, fn _k, left, right ->
      cond do
        right == nil -> :__delete__
        is_list(right) -> right
        is_map(left) and is_map(right) -> update_merge(left, right)
        true -> right
      end
    end)
    |> Enum.reject(fn {_k, v} -> v == :__delete__ end)
    |> Map.new()
  end

  defp add_to_gitignore(file_path) do
    cwd = ClaudeCode.Bootstrap.State.get_original_cwd()
    relative = get_relative_settings_file_path_for_source(:local_settings)

    Task.start(fn ->
      ClaudeCode.Utils.Git.Gitignore.add_file_glob_rule_to_gitignore(relative, cwd)
    end)
  end

  # ---------------------------------------------------------------------------
  # Merged settings
  # ---------------------------------------------------------------------------

  @doc """
  Return merged settings with validation errors from all enabled sources.

  Uses session-level caching.  Results are valid for the entire session unless
  `reset_settings_cache/0` is called.
  """
  @spec get_settings_with_errors() :: settings_with_errors()
  def get_settings_with_errors do
    case SettingsCache.get_session_settings_cache() do
      nil ->
        result = load_settings_from_disk()
        SettingsCache.set_session_settings_cache(result)
        result

      cached ->
        cached
    end
  end

  @doc "Return the merged settings map (no errors).  Returns at least `%{}`."
  @spec get_initial_settings() :: settings_json()
  def get_initial_settings do
    %{settings: settings} = get_settings_with_errors()
    settings || %{}
  end

  @doc """
  Return effective settings alongside raw per-source settings, freshly read
  from disk (resets cache for consistency).
  """
  @spec get_settings_with_sources() :: %{
          effective: settings_json(),
          sources: [%{source: setting_source(), settings: settings_json()}]
        }
  def get_settings_with_sources do
    SettingsCache.reset_settings_cache()

    sources =
      for source <- Constants.get_enabled_setting_sources(),
          settings = get_settings_for_source(source),
          is_map(settings),
          map_size(settings) > 0 do
        %{source: source, settings: settings}
      end

    %{effective: get_initial_settings(), sources: sources}
  end

  # ---------------------------------------------------------------------------
  # Convenience queries on specific sources
  # ---------------------------------------------------------------------------

  @doc "True if any trusted source has the `skipDangerousModePermissionPrompt` flag set."
  @spec has_skip_dangerous_mode_permission_prompt?() :: boolean()
  def has_skip_dangerous_mode_permission_prompt? do
    Enum.any?([:user_settings, :local_settings, :flag_settings, :policy_settings], fn src ->
      get_in(get_settings_for_source(src) || %{}, ["skipDangerousModePermissionPrompt"]) == true
    end)
  end

  @doc """
  True if any trusted source has the `skipAutoPermissionPrompt` flag set.
  Requires TRANSCRIPT_CLASSIFIER feature.
  """
  @spec has_auto_mode_opt_in?() :: boolean()
  def has_auto_mode_opt_in? do
    if ClaudeCode.Features.enabled?(:transcript_classifier) do
      Enum.any?([:user_settings, :local_settings, :flag_settings, :policy_settings], fn src ->
        get_in(get_settings_for_source(src) || %{}, ["skipAutoPermissionPrompt"]) == true
      end)
    else
      false
    end
  end

  @doc "Check whether any raw settings file (non-policy) contains `key`."
  @spec raw_settings_contains_key?(String.t()) :: boolean()
  def raw_settings_contains_key?(key) do
    Enum.any?(Constants.get_enabled_setting_sources(), fn source ->
      if source == :policy_settings do
        false
      else
        path = get_settings_file_path_for_source(source)

        if path do
          real_path = resolve_path(path)

          case File.read(real_path) do
            {:ok, content} when content != "" ->
              case Jason.decode(String.trim(content)) do
                {:ok, data} when is_map(data) -> Map.has_key?(data, key)
                _ -> false
              end

            _ ->
              false
          end
        else
          false
        end
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Private — disk loading
  # ---------------------------------------------------------------------------

  # Module-level flag to prevent recursive calls to loadSettingsFromDisk.
  # In Elixir we use the process dictionary for per-process guard.
  defp load_settings_from_disk do
    if Process.get(:cc_loading_settings) do
      %{settings: %{}, errors: []}
    else
      Process.put(:cc_loading_settings, true)

      try do
        do_load_settings_from_disk()
      after
        Process.delete(:cc_loading_settings)
      end
    end
  end

  defp do_load_settings_from_disk do
    # Lowest-priority base: plugin settings
    plugin_base = SettingsCache.get_plugin_settings_base() || %{}
    merged = plugin_base
    all_errors = []
    seen_errors = MapSet.new()
    seen_files = MapSet.new()

    {merged, all_errors, seen_errors, seen_files} =
      Enum.reduce(
        Constants.get_enabled_setting_sources(),
        {merged, all_errors, seen_errors, seen_files},
        &load_source/2
      )

    _ = seen_errors
    _ = seen_files

    %{settings: merged, errors: all_errors}
  end

  defp load_source(:policy_settings, {merged, errors, seen_errors, seen_files}) do
    {policy_settings, policy_errors} = collect_policy_settings()

    errors =
      Enum.reduce(policy_errors, errors, fn error, acc ->
        key = "#{error.file}:#{error.path}:#{error.message}"

        if MapSet.member?(seen_errors, key) do
          acc
        else
          [error | acc]
        end
      end)

    seen_errors =
      Enum.reduce(policy_errors, seen_errors, fn e, s ->
        MapSet.put(s, "#{e.file}:#{e.path}:#{e.message}")
      end)

    merged =
      if policy_settings, do: settings_merge(merged, policy_settings), else: merged

    {merged, errors, seen_errors, seen_files}
  end

  defp load_source(source, {merged, errors, seen_errors, seen_files}) do
    path = get_settings_file_path_for_source(source)

    {merged, errors, seen_errors, seen_files} =
      if path do
        real_path = path |> Path.expand() |> resolve_path()

        if MapSet.member?(seen_files, real_path) do
          {merged, errors, seen_errors, seen_files}
        else
          seen_files = MapSet.put(seen_files, real_path)
          %{settings: settings, errors: file_errors} = parse_settings_file(path)

          {errors, seen_errors} =
            Enum.reduce(file_errors, {errors, seen_errors}, fn e, {errs, seen} ->
              key = "#{e.file}:#{e.path}:#{e.message}"

              if MapSet.member?(seen, key) do
                {errs, seen}
              else
                {[e | errs], MapSet.put(seen, key)}
              end
            end)

          merged = if settings, do: settings_merge(merged, settings), else: merged

          {merged, errors, seen_errors, seen_files}
        end
      else
        {merged, errors, seen_errors, seen_files}
      end

    # Flag settings also merge inline settings
    if source == :flag_settings do
      inline = ClaudeCode.Bootstrap.State.get_flag_settings_inline()

      if inline do
        case Validation.validate_settings(inline) do
          {:ok, parsed} ->
            {settings_merge(merged, parsed), errors, seen_errors, seen_files}

          {:error, _} ->
            {merged, errors, seen_errors, seen_files}
        end
      else
        {merged, errors, seen_errors, seen_files}
      end
    else
      {merged, errors, seen_errors, seen_files}
    end
  end

  defp collect_policy_settings do
    policy_errors = []
    policy_settings = nil

    # 1. Remote
    remote = get_remote_managed_settings()

    {policy_settings, policy_errors} =
      if remote && map_size(remote) > 0 do
        case Validation.validate_settings(remote) do
          {:ok, s} -> {s, policy_errors}
          {:error, errs} -> {policy_settings, policy_errors ++ Enum.map(errs, &Map.put(&1, :file, "remote managed settings"))}
        end
      else
        {policy_settings, policy_errors}
      end

    # 2. Admin MDM
    {policy_settings, policy_errors} =
      if policy_settings == nil do
        mdm = MdmSettings.get_mdm_settings()

        if map_size(mdm.settings) > 0 do
          {mdm.settings, policy_errors ++ mdm.errors}
        else
          {nil, policy_errors ++ mdm.errors}
        end
      else
        {policy_settings, policy_errors}
      end

    # 3. File-based managed settings
    {policy_settings, policy_errors} =
      if policy_settings == nil do
        %{settings: s, errors: e} = load_managed_file_settings()
        {s, policy_errors ++ e}
      else
        {policy_settings, policy_errors}
      end

    # 4. HKCU
    {policy_settings, policy_errors} =
      if policy_settings == nil do
        hkcu = MdmSettings.get_hkcu_settings()

        if map_size(hkcu.settings) > 0 do
          {hkcu.settings, policy_errors ++ hkcu.errors}
        else
          {nil, policy_errors ++ hkcu.errors}
        end
      else
        {policy_settings, policy_errors}
      end

    {policy_settings, policy_errors}
  end

  # ---------------------------------------------------------------------------
  # Merge semantics
  # ---------------------------------------------------------------------------

  @doc "Merge two settings maps with the customised semantics (arrays deduplicated)."
  @spec settings_merge(settings_json(), settings_json()) :: settings_json()
  def settings_merge(base, override) when is_map(base) and is_map(override) do
    Map.merge(base, override, fn _k, left, right ->
      cond do
        is_list(left) and is_list(right) -> Enum.uniq(left ++ right)
        is_map(left) and is_map(right) -> settings_merge(left, right)
        true -> right
      end
    end)
  end

  @doc "Return managed settings key paths for diagnostic logging (one level expanded for nested keys)."
  @spec get_managed_settings_keys_for_logging(settings_json()) :: [String.t()]
  def get_managed_settings_keys_for_logging(settings) when is_map(settings) do
    expand = ~w[permissions sandbox hooks]

    settings
    |> Map.keys()
    |> Enum.flat_map(fn key ->
      if key in expand and is_map(settings[key]) do
        settings[key]
        |> Map.keys()
        |> Enum.map(&"#{key}.#{&1}")
      else
        [key]
      end
    end)
    |> Enum.sort()
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp user_settings_filename do
    cowork =
      ClaudeCode.Bootstrap.State.get_use_cowork_plugins() or
        ClaudeCode.Utils.EnvUtils.env_truthy?("CLAUDE_CODE_USE_COWORK_PLUGINS")

    if cowork, do: "cowork_settings.json", else: "settings.json"
  end

  defp get_remote_managed_settings do
    case function_exported?(
           ClaudeCode.Services.RemoteManagedSettings.SyncCacheState,
           :get_remote_managed_settings_sync_from_cache,
           0
         ) do
      true ->
        ClaudeCode.Services.RemoteManagedSettings.SyncCacheState.get_remote_managed_settings_sync_from_cache()

      false ->
        nil
    end
  end

  defp resolve_path(path) do
    case File.read_link(path) do
      {:ok, target} ->
        base = Path.dirname(path)
        Path.expand(target, base) |> resolve_path()

      {:error, _} ->
        path
    end
  end
end
