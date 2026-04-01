defmodule ClaudeCode.CLI.Update do
  @moduledoc """
  `claude update` subcommand handler.

  Ported from: src/cli/update.ts

  Checks for a newer version of Claude Code and performs the appropriate
  update strategy based on how it was installed:

  - **native** — delegates to the native installer helper
  - **npm-local** — updates the local `~/.claude/local` installation
  - **npm-global** — performs a global npm install
  - **package-manager** — prints instructions for the system package manager
    (Homebrew, winget, apk, etc.)
  - **development** — warns that development builds cannot be self-update

  ## Elixir notes

  The TypeScript source calls into several internal helpers
  (`autoUpdater`, `localInstaller`, `nativeInstaller`, …) that are not yet
  fully ported.  This module provides the full routing / output logic with
  stub calls to the helpers that can be wired up once those modules exist.

  All output goes through `IO.write/2` so it can be captured in tests.
  """

  alias ClaudeCode.CLI.Exit

  @version Application.compile_env(:claude_code, :version, "0.1.0")

  @doc """
  Run the update flow.  Exits the process on completion.
  """
  @spec run() :: no_return()
  def run do
    IO.write(:stdio, "Current version: #{@version}\n")

    channel = get_updates_channel()
    IO.write(:stdio, "Checking for updates to #{channel} version...\n")

    diagnostic = get_doctor_diagnostic()
    installation_type = diagnostic[:installation_type]

    # Warn about multiple installations
    if length(diagnostic[:multiple_installations] || []) > 1 do
      IO.write(:stdio, "\n")
      IO.write(:stdio, "Warning: Multiple installations found\n")

      Enum.each(diagnostic[:multiple_installations], fn install ->
        current = if installation_type == install[:type], do: " (currently running)", else: ""
        IO.write(:stdio, "- #{install[:type]} at #{install[:path]}#{current}\n")
      end)
    end

    # Display warnings
    Enum.each(diagnostic[:warnings] || [], fn warning ->
      IO.write(:stdio, "\n")
      IO.write(:stdio, "Warning: #{warning[:issue]}\n")
      IO.write(:stdio, "Fix: #{warning[:fix]}\n")
    end)

    # Cannot update a development build
    if installation_type == "development" do
      IO.write(:stdio, "\n")
      IO.write(:stdio, "Warning: Cannot update development build\n")
      Exit.cli_ok()
    end

    # Package-manager installations print instructions and exit
    if installation_type == "package-manager" do
      handle_package_manager_update(channel)
    end

    # Get latest version from registry
    latest_version =
      case get_latest_version(channel) do
        nil ->
          IO.write(:stderr, "Failed to check for updates\n")
          IO.write(:stderr, "Unable to fetch latest version from npm registry\n")
          Exit.cli_error()

        v ->
          v
      end

    if latest_version == @version do
      IO.write(:stdio, "Claude Code is up to date (#{@version})\n")
      Exit.cli_ok()
    end

    IO.write(:stdio, "New version available: #{latest_version} (current: #{@version})\n")
    IO.write(:stdio, "Installing update...\n")

    # Determine update method
    {use_local?, method_name} =
      case installation_type do
        "npm-local" ->
          {true, "local"}

        "npm-global" ->
          {false, "global"}

        "unknown" ->
          local_exists = local_installation_exists?()
          name = if local_exists, do: "local", else: "global"
          IO.write(:stdio, "Warning: Could not determine installation type\n")
          IO.write(:stdio, "Attempting #{name} update based on file detection...\n")
          {local_exists, name}

        other ->
          IO.write(:stderr, "Error: Cannot update #{other} installation\n")
          Exit.cli_error()
      end

    IO.write(:stdio, "Using #{method_name} installation update method...\n")

    status =
      if use_local? do
        install_or_update_local(channel)
      else
        install_global()
      end

    case status do
      :success ->
        IO.write(:stdio, "Successfully updated from #{@version} to version #{latest_version}\n")
        regenerate_completion_cache()

      :no_permissions ->
        IO.write(:stderr, "Error: Insufficient permissions to install update\n")

        if use_local? do
          IO.write(:stderr, "Try manually updating with:\n")
          IO.write(:stderr, "  cd ~/.claude/local && npm update @anthropic-ai/claude-code\n")
        else
          IO.write(:stderr, "Try running with sudo or fix npm permissions\n")
        end

        Exit.cli_error()

      :install_failed ->
        IO.write(:stderr, "Error: Failed to install update\n")
        Exit.cli_error()

      :in_progress ->
        IO.write(:stderr, "Error: Another instance is currently performing an update\n")
        IO.write(:stderr, "Please wait and try again later\n")
        Exit.cli_error()
    end

    Exit.cli_ok()
  end

  # ── Stub helpers — wire to real modules when ported ───────────────────

  @spec get_updates_channel() :: String.t()
  defp get_updates_channel do
    # TODO: wire to ClaudeCode.Utils.Settings.get_initial_settings/0
    System.get_env("CLAUDE_CODE_UPDATE_CHANNEL", "latest")
  end

  @spec get_doctor_diagnostic() :: map()
  defp get_doctor_diagnostic do
    # TODO: wire to ClaudeCode.Utils.DoctorDiagnostic.get_doctor_diagnostic/0
    %{
      installation_type: detect_installation_type(),
      multiple_installations: [],
      warnings: [],
      config_install_method: "not set"
    }
  end

  @spec detect_installation_type() :: String.t()
  defp detect_installation_type do
    cond do
      System.get_env("CLAUDE_CODE_INSTALL_TYPE") ->
        System.get_env("CLAUDE_CODE_INSTALL_TYPE")

      File.exists?("/usr/local/bin/claude") ->
        "native"

      File.exists?(Path.expand("~/.claude/local/node_modules/.bin/claude")) ->
        "npm-local"

      true ->
        "unknown"
    end
  end

  @spec get_latest_version(String.t()) :: String.t() | nil
  defp get_latest_version(_channel) do
    # TODO: wire to ClaudeCode.Utils.AutoUpdater.get_latest_version/1
    # Stub: try to read version from npm registry via HTTP
    nil
  end

  @spec local_installation_exists?() :: boolean()
  defp local_installation_exists? do
    File.exists?(Path.expand("~/.claude/local"))
  end

  @spec install_or_update_local(String.t()) :: atom()
  defp install_or_update_local(_channel) do
    # TODO: wire to ClaudeCode.Utils.LocalInstaller.install_or_update/1
    :install_failed
  end

  @spec install_global() :: atom()
  defp install_global do
    # TODO: wire to ClaudeCode.Utils.AutoUpdater.install_global_package/0
    :install_failed
  end

  @spec regenerate_completion_cache() :: :ok
  defp regenerate_completion_cache do
    # TODO: wire to ClaudeCode.Utils.CompletionCache.regenerate/0
    :ok
  end

  @spec handle_package_manager_update(String.t()) :: no_return()
  defp handle_package_manager_update(channel) do
    pkg_manager = detect_package_manager()
    IO.write(:stdio, "\n")

    latest = get_latest_version(channel)
    needs_update = latest && latest != @version

    case pkg_manager do
      "homebrew" ->
        IO.write(:stdio, "Claude is managed by Homebrew.\n")

        if needs_update do
          IO.write(:stdio, "Update available: #{@version} -> #{latest}\n")
          IO.write(:stdio, "\nTo update, run:\n")
          IO.write(:stdio, "  brew upgrade claude-code\n")
        else
          IO.write(:stdio, "Claude is up to date!\n")
        end

      "winget" ->
        IO.write(:stdio, "Claude is managed by winget.\n")

        if needs_update do
          IO.write(:stdio, "Update available: #{@version} -> #{latest}\n")
          IO.write(:stdio, "\nTo update, run:\n")
          IO.write(:stdio, "  winget upgrade Anthropic.ClaudeCode\n")
        else
          IO.write(:stdio, "Claude is up to date!\n")
        end

      "apk" ->
        IO.write(:stdio, "Claude is managed by apk.\n")

        if needs_update do
          IO.write(:stdio, "Update available: #{@version} -> #{latest}\n")
          IO.write(:stdio, "\nTo update, run:\n")
          IO.write(:stdio, "  apk upgrade claude-code\n")
        else
          IO.write(:stdio, "Claude is up to date!\n")
        end

      _ ->
        IO.write(:stdio, "Claude is managed by a package manager.\n")
        IO.write(:stdio, "Please use your package manager to update.\n")
    end

    Exit.cli_ok()
  end

  @spec detect_package_manager() :: String.t() | nil
  defp detect_package_manager do
    # TODO: wire to ClaudeCode.Utils.NativeInstaller.get_package_manager/0
    cond do
      System.find_executable("brew") -> "homebrew"
      System.find_executable("winget") -> "winget"
      System.find_executable("apk") -> "apk"
      true -> nil
    end
  end
end
