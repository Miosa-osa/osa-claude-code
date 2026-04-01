defmodule ClaudeCode.Utils.Settings.Mdm.Settings do
  @moduledoc """
  MDM (Mobile Device Management) profile enforcement for Claude Code managed
  settings.

  Mirrors `mdm/settings.ts`.

  Reads enterprise settings from OS-level MDM configuration:
  * **macOS** — `com.anthropic.claudecode` preference domain
    (`/Library/Managed Preferences/` only — NOT user-writable
    `~/Library/Preferences/`)
  * **Windows** — `HKLM\\SOFTWARE\\Policies\\ClaudeCode` (admin-only)
    and `HKCU\\SOFTWARE\\Policies\\ClaudeCode` (user-writable, lowest priority)
  * **Linux** — no MDM equivalent; uses
    `/etc/claude-code/managed-settings.json` instead.

  Policy settings use "first source wins" — the highest-priority source that
  has content provides all policy settings.

  Priority: remote > HKLM/plist > managed-settings.json > HKCU

  State is held in a named GenServer (agent) so it survives process restarts
  and is accessible synchronously from any process.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Utils.Settings.Mdm.Constants
  alias ClaudeCode.Utils.Settings.Mdm.RawRead
  alias ClaudeCode.Utils.Settings.ManagedPath
  alias ClaudeCode.Utils.Settings.Validation

  @type validation_error :: map()
  @type mdm_result :: %{settings: map(), errors: [validation_error()]}

  @empty_result %{settings: %{}, errors: []}

  # ---------------------------------------------------------------------------
  # Public synchronous API (used by settings pipeline)
  # ---------------------------------------------------------------------------

  @doc """
  Return admin-controlled MDM settings from the session cache.

  Sources: macOS `/Library/Managed Preferences/` or Windows HKLM registry.
  Does NOT include HKCU — use `get_hkcu_settings/0` for that.
  """
  @spec get_mdm_settings() :: mdm_result()
  def get_mdm_settings do
    GenServer.call(__MODULE__, :get_mdm)
  end

  @doc """
  Return HKCU registry settings (user-writable, lowest policy priority).

  Only relevant on Windows; returns empty on other platforms.
  """
  @spec get_hkcu_settings() :: mdm_result()
  def get_hkcu_settings do
    GenServer.call(__MODULE__, :get_hkcu)
  end

  @doc "Clear both caches, forcing a fresh read on next load."
  @spec clear_mdm_settings_cache() :: :ok
  def clear_mdm_settings_cache do
    GenServer.cast(__MODULE__, :clear)
  end

  @doc "Update both caches directly (used by the change-detector poll)."
  @spec set_mdm_settings_cache(mdm_result(), mdm_result()) :: :ok
  def set_mdm_settings_cache(mdm, hkcu) do
    GenServer.cast(__MODULE__, {:set, mdm, hkcu})
  end

  # ---------------------------------------------------------------------------
  # Async startup
  # ---------------------------------------------------------------------------

  @doc """
  Kick off async MDM/HKCU reads.  Call as early as possible in startup so the
  subprocess runs in parallel with module loading.
  """
  @spec start_mdm_settings_load() :: :ok
  def start_mdm_settings_load do
    GenServer.cast(__MODULE__, :start_load)
  end

  @doc """
  Ensure MDM settings are loaded before the first settings read.
  If `start_mdm_settings_load/0` was called early enough this resolves immediately.
  """
  @spec ensure_mdm_settings_loaded() :: :ok
  def ensure_mdm_settings_loaded do
    GenServer.call(__MODULE__, :ensure_loaded, 10_000)
  end

  # ---------------------------------------------------------------------------
  # Refresh (used by 30-minute poll in ChangeDetector)
  # ---------------------------------------------------------------------------

  @doc """
  Fire a fresh MDM subprocess read and parse the results.
  Does NOT update the cache — caller decides whether to apply.
  """
  @spec refresh_mdm_settings() :: {:ok, %{mdm: mdm_result(), hkcu: mdm_result()}}
  def refresh_mdm_settings do
    case RawRead.fire_raw_read() do
      {:ok, raw} ->
        {:ok, consume_raw_read_result(raw)}

      {:error, _} ->
        {:ok, %{mdm: @empty_result, hkcu: @empty_result}}
    end
  end

  # ---------------------------------------------------------------------------
  # Parsing helpers (public for testing)
  # ---------------------------------------------------------------------------

  @doc """
  Parse JSON command output (plutil stdout or registry JSON value) into
  validated settings.  Filters invalid permission rules before schema
  validation so one bad rule does not reject the entire MDM settings blob.
  """
  @spec parse_command_output_as_settings(String.t(), String.t()) :: mdm_result()
  def parse_command_output_as_settings(stdout, source_path) do
    case Jason.decode(stdout) do
      {:error, _} ->
        @empty_result

      {:ok, data} when not is_map(data) ->
        @empty_result

      {:ok, data} ->
        {filtered_data, rule_warnings} =
          Validation.filter_invalid_permission_rules(data, source_path)

        case Validation.validate_settings(filtered_data) do
          {:ok, settings} ->
            %{settings: settings, errors: rule_warnings}

          {:error, errors} ->
            errors_with_file = Enum.map(errors, &Map.put(&1, :file, source_path))
            %{settings: %{}, errors: rule_warnings ++ errors_with_file}
        end
    end
  end

  @doc """
  Parse `reg query` stdout to extract a registry string value.

  Matches both `REG_SZ` and `REG_EXPAND_SZ`, case-insensitive.

  Expected format:
      Settings    REG_SZ    {"json":"value"}
  """
  @spec parse_reg_query_stdout(String.t(), String.t()) :: String.t() | nil
  def parse_reg_query_stdout(stdout, value_name \\ "Settings") do
    escaped = Regex.escape(value_name)
    re = ~r/^\s+#{escaped}\s+REG_(?:EXPAND_)?SZ\s+(.*)$/im

    case Regex.run(re, stdout, capture: :all_but_first) do
      [match] -> String.trim_trailing(match)
      nil -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # GenServer lifecycle
  # ---------------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    state = %{
      mdm: nil,
      hkcu: nil,
      loading: false,
      load_task: nil
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:get_mdm, _from, %{mdm: mdm} = state) do
    {:reply, mdm || @empty_result, state}
  end

  def handle_call(:get_hkcu, _from, %{hkcu: hkcu} = state) do
    {:reply, hkcu || @empty_result, state}
  end

  def handle_call(:ensure_loaded, from, %{loading: true, load_task: task} = state)
      when task != nil do
    # Wait for the in-flight task
    result = Task.await(task, 8_000)
    {mdm, hkcu} = parse_task_result(result)
    new_state = %{state | mdm: mdm, hkcu: hkcu, loading: false, load_task: nil}
    GenServer.reply(from, :ok)
    {:noreply, new_state}
  end

  def handle_call(:ensure_loaded, _from, state) do
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_cast(:start_load, %{loading: false, mdm: nil} = state) do
    task =
      Task.async(fn ->
        case RawRead.fire_raw_read() do
          {:ok, raw} -> {:ok, consume_raw_read_result(raw)}
          {:error, _} = err -> err
        end
      end)

    {:noreply, %{state | loading: true, load_task: task}}
  end

  def handle_cast(:start_load, state), do: {:noreply, state}

  def handle_cast(:clear, state) do
    {:noreply, %{state | mdm: nil, hkcu: nil, loading: false, load_task: nil}}
  end

  def handle_cast({:set, mdm, hkcu}, state) do
    {:noreply, %{state | mdm: mdm, hkcu: hkcu}}
  end

  # ---------------------------------------------------------------------------
  # Private — raw-read result parsing
  # ---------------------------------------------------------------------------

  defp consume_raw_read_result(%{plist_stdouts: plist_stdouts} = raw)
       when is_list(plist_stdouts) and length(plist_stdouts) > 0 do
    %{stdout: stdout, label: label} = hd(plist_stdouts)
    result = parse_command_output_as_settings(stdout, label)

    if map_size(result.settings) > 0 do
      %{mdm: result, hkcu: @empty_result}
    else
      consume_hklm_or_hkcu(raw)
    end
  end

  defp consume_raw_read_result(raw) do
    consume_hklm_or_hkcu(raw)
  end

  defp consume_hklm_or_hkcu(%{hklm_stdout: hklm_stdout} = raw)
       when is_binary(hklm_stdout) do
    json_str = parse_reg_query_stdout(hklm_stdout)

    if json_str do
      result =
        parse_command_output_as_settings(
          json_str,
          "Registry: #{Constants.windows_registry_key_path_hklm()}\\#{Constants.windows_registry_value_name()}"
        )

      if map_size(result.settings) > 0 do
        return(%{mdm: result, hkcu: @empty_result})
      end
    end

    consume_file_or_hkcu(raw)
  end

  defp consume_hklm_or_hkcu(raw), do: consume_file_or_hkcu(raw)

  defp consume_file_or_hkcu(%{hkcu_stdout: hkcu_stdout} = _raw) do
    # If a file-based managed-settings.json exists, skip HKCU
    if has_managed_settings_file?() do
      %{mdm: @empty_result, hkcu: @empty_result}
    else
      hkcu_result =
        case hkcu_stdout do
          s when is_binary(s) ->
            json_str = parse_reg_query_stdout(s)

            if json_str do
              parse_command_output_as_settings(
                json_str,
                "Registry: #{Constants.windows_registry_key_path_hkcu()}\\#{Constants.windows_registry_value_name()}"
              )
            else
              @empty_result
            end

          _ ->
            @empty_result
        end

      %{mdm: @empty_result, hkcu: hkcu_result}
    end
  end

  defp has_managed_settings_file? do
    managed_dir = ManagedPath.get_managed_file_path()
    file_path = Path.join(managed_dir, "managed-settings.json")

    case File.read(file_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} when is_map(data) and map_size(data) > 0 -> true
          _ -> false
        end

      {:error, _} ->
        # Check drop-in directory
        drop_in_dir = ManagedPath.get_managed_settings_drop_in_dir()

        case File.ls(drop_in_dir) do
          {:ok, entries} ->
            Enum.any?(entries, fn name ->
              String.ends_with?(name, ".json") and not String.starts_with?(name, ".") and
                drop_in_file_has_content?(Path.join(drop_in_dir, name))
            end)

          {:error, _} ->
            false
        end
    end
  end

  defp drop_in_file_has_content?(path) do
    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} when is_map(data) and map_size(data) > 0 -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp parse_task_result({:ok, %{mdm: mdm, hkcu: hkcu}}), do: {mdm, hkcu}
  defp parse_task_result(_), do: {@empty_result, @empty_result}

  # Unused return helper (kept for clarity)
  defp return(val), do: val
end
