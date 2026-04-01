defmodule ClaudeCode.Utils.Settings.ManagedPath do
  @moduledoc """
  Platform-specific paths for enterprise/managed settings.

  Mirrors `managedPath.ts` — the single source of truth for where
  `managed-settings.json` and the `managed-settings.d/` drop-in directory live.

  The path is computed once per process and memoized via a persistent term.
  """

  @pt_key {__MODULE__, :managed_file_path}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Return the managed settings base directory for the current platform.

  Precedence:
  1. `CLAUDE_CODE_MANAGED_SETTINGS_PATH` env var (ant/internal builds only,
     controlled by `USER_TYPE=ant`)
  2. Platform default:
     * macOS:   `/Library/Application Support/ClaudeCode`
     * Windows: `C:\\Program Files\\ClaudeCode`
     * Linux:   `/etc/claude-code`
  """
  @spec get_managed_file_path() :: String.t()
  def get_managed_file_path do
    case :persistent_term.get(@pt_key, nil) do
      nil ->
        path = compute_managed_file_path()
        :persistent_term.put(@pt_key, path)
        path

      cached ->
        cached
    end
  end

  @doc """
  Return the `managed-settings.d/` drop-in directory path.

  Files inside this directory are merged in alphabetical order on top of
  `managed-settings.json` — later filenames win (systemd/sudoers convention).
  """
  @spec get_managed_settings_drop_in_dir() :: String.t()
  def get_managed_settings_drop_in_dir do
    Path.join(get_managed_file_path(), "managed-settings.d")
  end

  @doc "Clear the memoized path (for testing)."
  @spec reset_for_testing() :: :ok
  def reset_for_testing do
    :persistent_term.erase(@pt_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp compute_managed_file_path do
    # Ant/internal override
    user_type = System.get_env("USER_TYPE")
    override = System.get_env("CLAUDE_CODE_MANAGED_SETTINGS_PATH")

    if user_type == "ant" && is_binary(override) && override != "" do
      override
    else
      platform_default()
    end
  end

  defp platform_default do
    case ClaudeCode.Utils.Platform.get_platform() do
      :macos -> "/Library/Application Support/ClaudeCode"
      :windows -> ~S|C:\Program Files\ClaudeCode|
      _ -> "/etc/claude-code"
    end
  end
end
