defmodule ClaudeCode.Commands.Desktop do
  @moduledoc """
  /desktop command — hand off to the Claude desktop app.

  Ported from: src/commands/desktop/desktop.tsx

  The TS source renders a `<DesktopHandoff>` component that checks whether
  the Claude desktop app is installed and guides the user through opening
  the current session in the app. This Elixir port exposes the same logic
  as functions.

  ## What it does

  1. Detect whether the Claude desktop app is installed (macOS: check
     `/Applications/Claude.app`; Windows: check registry / known path;
     Linux: check `~/.local/share/applications/claude.desktop`).
  2. If installed: open the session URL in the desktop app via a custom
     URL scheme (`claude://`) or `open`/`xdg-open`.
  3. If not installed: return the download URL so the user can visit it.

  ## Return values

  `call/0` returns one of:
    - `{:ok, :opened, url}` — successfully opened the desktop app.
    - `{:ok, :not_installed, download_url}` — app not found; provide link.
    - `{:ok, :unsupported}` — platform does not support the desktop app.
    - `{:error, reason}` — unexpected failure.
  """

  @desktop_download_url "https://claude.ai/download"
  @desktop_url_scheme "claude://"

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Handle the /desktop command.
  """
  @spec call() :: {:ok, :opened | :not_installed | :unsupported, String.t()} | {:error, String.t()}
  def call do
    case detect_platform() do
      :unsupported ->
        {:ok, :unsupported, "The Claude desktop app is not available on this platform."}

      platform ->
        if desktop_app_installed?(platform) do
          open_desktop_app(platform)
        else
          {:ok, :not_installed, @desktop_download_url}
        end
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp detect_platform do
    case :os.type() do
      {:unix, :darwin} -> :macos
      {:win32, _} -> :windows
      {:unix, :linux} -> :linux
      _ -> :unsupported
    end
  end

  defp desktop_app_installed?(:macos) do
    File.exists?("/Applications/Claude.app") or
      File.exists?(Path.expand("~/Applications/Claude.app"))
  end

  defp desktop_app_installed?(:windows) do
    local_app_data = System.get_env("LOCALAPPDATA") || ""
    app_path = Path.join([local_app_data, "Programs", "Claude", "Claude.exe"])
    File.exists?(app_path)
  end

  defp desktop_app_installed?(:linux) do
    desktop_file = Path.expand("~/.local/share/applications/claude.desktop")

    File.exists?(desktop_file) or
      File.exists?("/usr/share/applications/claude.desktop") or
      not is_nil(System.find_executable("claude-desktop"))
  end

  defp open_desktop_app(:macos) do
    url = @desktop_url_scheme
    case System.cmd("open", [url], stderr_to_stdout: true) do
      {_, 0} -> {:ok, :opened, url}
      {err, _} -> {:error, String.trim(err)}
    end
  end

  defp open_desktop_app(:windows) do
    url = @desktop_url_scheme
    case System.cmd("cmd", ["/c", "start", url], stderr_to_stdout: true) do
      {_, 0} -> {:ok, :opened, url}
      {err, _} -> {:error, String.trim(err)}
    end
  end

  defp open_desktop_app(:linux) do
    url = @desktop_url_scheme
    case System.cmd("xdg-open", [url], stderr_to_stdout: true) do
      {_, 0} -> {:ok, :opened, url}
      {err, _} -> {:error, String.trim(err)}
    end
  end
end
