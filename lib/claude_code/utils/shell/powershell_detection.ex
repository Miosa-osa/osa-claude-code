defmodule ClaudeCode.Utils.Shell.PowershellDetection do
  @moduledoc """
  PowerShell binary detection utilities.

  Ported from `src/utils/shell/powershellDetection.ts`.

  Provides functions to locate the PowerShell executable on the system and
  determine whether it is PowerShell Core (`pwsh`, 7+) or Desktop (`powershell`, 5.1).

  ## Snap launcher workaround

  On Linux, if the PATH-resolved `pwsh` path points to a snap launcher
  (`/snap/...`) — directly or via a symlink — the snap launcher may hang in
  subprocesses while snapd initializes confinement. This function probes known
  apt/rpm install locations instead:

  * `/opt/microsoft/powershell/7/pwsh`
  * `/usr/bin/pwsh`

  On Windows and macOS, PATH lookup is sufficient.

  ## Caching

  `get_cached_powershell_path/0` memoises the result in a module attribute
  backed by `:persistent_term`. Call `reset_powershell_cache/0` in tests.
  """

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type powershell_edition :: :core | :desktop

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Find the PowerShell binary, preferring `pwsh` (Core 7+) over `powershell` (5.1).

  Returns the absolute path to the binary or `nil` if not found.
  """
  @spec find_powershell() :: String.t() | nil
  def find_powershell do
    case which("pwsh") do
      nil ->
        which("powershell")

      pwsh_path ->
        if linux?() do
          resolve_linux_pwsh(pwsh_path)
        else
          pwsh_path
        end
    end
  end

  @doc """
  Cached version of `find_powershell/0`. Memoises in `:persistent_term`.
  """
  @spec get_cached_powershell_path() :: String.t() | nil
  def get_cached_powershell_path do
    case :persistent_term.get({__MODULE__, :cached_path}, :not_set) do
      :not_set ->
        path = find_powershell()
        :persistent_term.put({__MODULE__, :cached_path}, path)
        path

      path ->
        path
    end
  end

  @doc """
  Infer the PowerShell edition from the binary name without spawning a process.

  * `pwsh` / `pwsh.exe` → `:core` (PowerShell 7+)
  * `powershell` / `powershell.exe` → `:desktop` (Windows PowerShell 5.1)

  Returns `nil` if PowerShell is not found.
  """
  @spec get_powershell_edition() :: powershell_edition() | nil
  def get_powershell_edition do
    case get_cached_powershell_path() do
      nil ->
        nil

      path ->
        base =
          path
          |> String.split(~r|[/\\]|)
          |> List.last()
          |> String.downcase()
          |> String.replace_suffix(".exe", "")

        if base == "pwsh", do: :core, else: :desktop
    end
  end

  @doc """
  Reset the cached PowerShell path. Only for testing.
  """
  @spec reset_powershell_cache() :: :ok
  def reset_powershell_cache do
    :persistent_term.put({__MODULE__, :cached_path}, :not_set)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp linux? do
    case :os.type() do
      {:unix, :linux} -> true
      _ -> false
    end
  end

  defp resolve_linux_pwsh(pwsh_path) do
    # Resolve symlinks to detect snap launchers
    resolved = File.read_link(pwsh_path) |> resolve_link(pwsh_path)

    if String.starts_with?(pwsh_path, "/snap/") or String.starts_with?(resolved, "/snap/") do
      # Try known apt/rpm install locations
      direct =
        probe_path("/opt/microsoft/powershell/7/pwsh") ||
          probe_path("/usr/bin/pwsh")

      case direct do
        nil ->
          pwsh_path

        d ->
          resolved_direct = File.read_link(d) |> resolve_link(d)

          if not String.starts_with?(d, "/snap/") and
               not String.starts_with?(resolved_direct, "/snap/") do
            d
          else
            pwsh_path
          end
      end
    else
      pwsh_path
    end
  end

  defp resolve_link({:ok, target}, _original) do
    # Resolve relative symlinks relative to the link's directory
    if String.starts_with?(target, "/") do
      target
    else
      target
    end
  end

  defp resolve_link({:error, _}, original), do: original

  defp probe_path(path) do
    case File.stat(path) do
      {:ok, %{type: :regular}} -> path
      _ -> nil
    end
  end

  defp which(cmd) do
    case System.find_executable(cmd) do
      nil -> nil
      path -> path
    end
  end
end
