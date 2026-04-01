defmodule ClaudeCode.Utils.Shell.ShellToolUtils do
  @moduledoc """
  Runtime gate utilities for shell tools.

  Ported from `src/utils/shell/shellToolUtils.ts`.

  Provides `is_powershell_tool_enabled/0` which determines at runtime whether
  the PowerShellTool should be shown in the tool registry and used for `!`
  commands.

  ## PowerShell gate logic

  * **Non-Windows platforms** → always `false` (the permission engine uses
    Win32-specific path normalizations)
  * **Windows, `USER_TYPE=ant`** → enabled by default; disabled by setting
    `CLAUDE_CODE_USE_POWERSHELL_TOOL=0` (or `false`, `no`, empty string)
  * **Windows, any other `USER_TYPE`** → disabled by default; enabled by
    setting `CLAUDE_CODE_USE_POWERSHELL_TOOL=1` (or `true`, `yes`)
  """

  @shell_tool_names ["Bash", "PowerShell"]

  @doc "All shell tool names."
  @spec shell_tool_names() :: [String.t()]
  def shell_tool_names, do: @shell_tool_names

  @doc """
  Return `true` when the PowerShellTool should be active.

  Only possible on Windows. Uses the ant/external distinction encoded in
  `USER_TYPE` to choose opt-in vs opt-out behavior.
  """
  @spec is_powershell_tool_enabled() :: boolean()
  def is_powershell_tool_enabled do
    if get_platform() != :windows do
      false
    else
      user_type = System.get_env("USER_TYPE")
      ps_env = System.get_env("CLAUDE_CODE_USE_POWERSHELL_TOOL")

      if user_type == "ant" do
        not env_defined_falsy?(ps_env)
      else
        env_truthy?(ps_env)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp get_platform do
    case :os.type() do
      {:win32, _} -> :windows
      {:unix, :darwin} -> :macos
      {:unix, _} -> :linux
    end
  end

  # A defined environment variable is "falsy" when set to "0", "false", "no",
  # or the empty string. `nil` (not set) is NOT considered falsy here.
  defp env_defined_falsy?(nil), do: false
  defp env_defined_falsy?(val), do: String.downcase(String.trim(val)) in ["0", "false", "no", ""]

  # A defined environment variable is "truthy" when set to "1", "true", or "yes".
  defp env_truthy?(nil), do: false
  defp env_truthy?(val), do: String.downcase(String.trim(val)) in ["1", "true", "yes"]
end
