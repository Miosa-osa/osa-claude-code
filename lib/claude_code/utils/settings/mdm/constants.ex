defmodule ClaudeCode.Utils.Settings.Mdm.Constants do
  @moduledoc """
  Shared constants and path helpers for MDM (Mobile Device Management) settings.

  Mirrors `mdm/constants.ts` — deliberately has zero heavy imports so it can
  be used from `Mdm.RawRead` without creating circular dependencies.

  Policy settings use "first source wins" at the highest priority available:
    remote → HKLM/plist → managed-settings.json → HKCU
  """

  @macos_preference_domain "com.anthropic.claudecode"

  # Windows registry key paths live under SOFTWARE\Policies which is on the
  # WOW64 shared key list — both 32-bit and 64-bit processes see the same
  # values without redirection.
  @windows_registry_key_path_hklm "HKLM\\SOFTWARE\\Policies\\ClaudeCode"
  @windows_registry_key_path_hkcu "HKCU\\SOFTWARE\\Policies\\ClaudeCode"
  @windows_registry_value_name "Settings"

  @plutil_path "/usr/bin/plutil"
  @plutil_args_prefix ["-convert", "json", "-o", "-", "--"]
  @mdm_subprocess_timeout_ms 5_000

  @doc "macOS preference domain for Claude Code MDM profiles."
  @spec macos_preference_domain() :: String.t()
  def macos_preference_domain, do: @macos_preference_domain

  @doc "Windows registry key path for admin-only (HKLM) settings."
  @spec windows_registry_key_path_hklm() :: String.t()
  def windows_registry_key_path_hklm, do: @windows_registry_key_path_hklm

  @doc "Windows registry key path for user-writable (HKCU) settings."
  @spec windows_registry_key_path_hkcu() :: String.t()
  def windows_registry_key_path_hkcu, do: @windows_registry_key_path_hkcu

  @doc "Windows registry value name containing the JSON settings blob."
  @spec windows_registry_value_name() :: String.t()
  def windows_registry_value_name, do: @windows_registry_value_name

  @doc "Path to macOS plutil binary."
  @spec plutil_path() :: String.t()
  def plutil_path, do: @plutil_path

  @doc "Arguments prefix for plutil JSON conversion (append plist file path)."
  @spec plutil_args_prefix() :: [String.t()]
  def plutil_args_prefix, do: @plutil_args_prefix

  @doc "Timeout in milliseconds for MDM subprocess invocations."
  @spec mdm_subprocess_timeout_ms() :: non_neg_integer()
  def mdm_subprocess_timeout_ms, do: @mdm_subprocess_timeout_ms

  @doc """
  Build the list of macOS plist file paths in priority order (highest first).

  Priority:
  1. `/Library/Managed Preferences/<username>/com.anthropic.claudecode.plist`
     (per-user, managed by MDM)
  2. `/Library/Managed Preferences/com.anthropic.claudecode.plist`
     (device-level, managed by MDM)
  3. `~/Library/Preferences/com.anthropic.claudecode.plist`
     (user-writable, ant/internal builds only)
  """
  @spec get_macos_plist_paths() :: [%{path: String.t(), label: String.t()}]
  def get_macos_plist_paths do
    paths = []

    username =
      case System.cmd("whoami", [], stderr_to_stdout: true) do
        {name, 0} -> String.trim(name)
        _ -> ""
      end

    paths =
      if username != "" do
        [
          %{
            path:
              "/Library/Managed Preferences/#{username}/#{@macos_preference_domain}.plist",
            label: "per-user managed preferences"
          }
          | paths
        ]
      else
        paths
      end

    paths = [
      %{
        path: "/Library/Managed Preferences/#{@macos_preference_domain}.plist",
        label: "device-level managed preferences"
      }
      | paths
    ]

    # ant/internal builds only
    paths =
      if System.get_env("USER_TYPE") == "ant" do
        home = System.user_home!()

        [
          %{
            path: Path.join([home, "Library", "Preferences", "#{@macos_preference_domain}.plist"]),
            label: "user preferences (ant-only)"
          }
          | paths
        ]
      else
        paths
      end

    Enum.reverse(paths)
  end
end
