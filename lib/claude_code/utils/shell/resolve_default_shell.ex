defmodule ClaudeCode.Utils.Shell.ResolveDefaultShell do
  @moduledoc """
  Default shell resolution for input-box `!` commands.

  Ported from `src/utils/shell/resolveDefaultShell.ts`.

  ## Resolution order

  1. `ClaudeCode.Utils.Settings.get_initial_settings().default_shell` (when available)
  2. `"bash"` (platform default on all platforms)

  The platform default is `"bash"` everywhere — Windows users are NOT
  automatically switched to PowerShell, which would break existing Windows
  users that rely on bash hooks. (docs/design/ps-shell-selection.md §4.2)
  """

  @type shell_type :: :bash | :powershell

  @doc """
  Resolve the default shell for input-box `!` commands.

  Returns `:bash` or `:powershell`. Defaults to `:bash` when no configuration
  is available.
  """
  @spec resolve_default_shell() :: shell_type()
  def resolve_default_shell do
    try do
      settings = ClaudeCode.Utils.Settings.get_initial_settings()
      Map.get(settings, :default_shell) || :bash
    rescue
      _ -> :bash
    end
  end
end
