defmodule ClaudeCode.Commands.SandboxToggle do
  @moduledoc """
  `/sandbox` — toggle Docker sandbox mode and manage excluded commands.

  Ported from:
    src/commands/sandbox-toggle/index.ts
    src/commands/sandbox-toggle/sandbox-toggle.tsx

  ## Sub-commands

    * No args — return the current sandbox status (for the UI to show a menu)
    * `"exclude <pattern>"` — add a command pattern to the excluded list
      (patterns matching this are run outside the sandbox)

  ## Visibility

  The command is hidden on platforms where sandboxing is not supported or
  not in the enabled-platforms list.  `is_visible?/0` replicates the TS
  `isHidden` getter.

  ## Sandbox manager

  All sandbox state queries and mutations delegate to
  `ClaudeCode.Utils.Sandbox`.
  """

  alias ClaudeCode.Utils.Config
  alias ClaudeCode.Utils.Sandbox

  @name "sandbox"
  @description "Configure Docker sandbox mode"
  @argument_hint ~s(exclude "command pattern")
  @type_tag :local_jsx

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @doc """
  Dynamic description shown in the command palette.

  Mirrors the `get description()` getter in the TS index.ts.
  """
  @spec description() :: String.t()
  def description do
    enabled = Sandbox.sandboxing_enabled?()
    auto_allow = Sandbox.auto_allow_bash_if_sandboxed?()
    allow_unsandboxed = Sandbox.unsandboxed_commands_allowed?()
    locked = Sandbox.settings_locked_by_policy?()
    has_deps = Sandbox.check_dependencies().errors == []

    icon =
      cond do
        not has_deps -> "⚠"
        enabled -> "✔"
        true -> "○"
      end

    status =
      if enabled do
        base = if auto_allow, do: "sandbox enabled (auto-allow)", else: "sandbox enabled"
        base <> if(allow_unsandboxed, do: ", fallback allowed", else: "")
      else
        "sandbox disabled"
      end

    suffix = if locked, do: " (managed)", else: ""
    "#{icon} #{status}#{suffix} (⏎ to configure)"
  end

  @spec argument_hint() :: String.t()
  def argument_hint, do: @argument_hint

  @spec type() :: atom()
  def type, do: @type_tag

  @doc """
  Returns `false` when the command should be hidden from the palette.

  Hidden when the platform does not support sandboxing or is not in the
  `enabledPlatforms` list (enterprise setting).
  """
  @spec is_visible?() :: boolean()
  def is_visible? do
    Sandbox.supported_platform?() and Sandbox.platform_in_enabled_list?()
  end

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the sandbox command.

  `args` is the raw argument string passed after `/sandbox`.

  Returns one of:
    * `{:ok, :show_menu, dep_check}` — show interactive sandbox-settings menu
    * `{:ok, :excluded, pattern, path}` — pattern was added to excluded list
    * `{:error, String.t()}` — an error message to display to the user
  """
  @spec call(String.t(), keyword()) ::
          {:ok, :show_menu, map()}
          | {:ok, :excluded, String.t(), String.t()}
          | {:error, String.t()}
  def call(args \\ "", _opts \\ []) do
    cond do
      not Sandbox.supported_platform?() ->
        platform = Sandbox.current_platform()

        msg =
          if platform == :wsl do
            "Error: Sandboxing requires WSL2. WSL1 is not supported."
          else
            "Error: Sandboxing is currently only supported on macOS, Linux, and WSL2."
          end

        {:error, msg}

      not Sandbox.platform_in_enabled_list?() ->
        platform = Sandbox.current_platform()

        {:error,
         "Error: Sandboxing is disabled for this platform (#{platform}) via the enabledPlatforms setting."}

      Sandbox.settings_locked_by_policy?() ->
        {:error,
         "Error: Sandbox settings are overridden by a higher-priority configuration and cannot be changed locally."}

      true ->
        handle_args(String.trim(args))
    end
  end

  # ── Argument dispatch ─────────────────────────────────────────────────────

  @spec handle_args(String.t()) ::
          {:ok, :show_menu, map()}
          | {:ok, :excluded, String.t(), String.t()}
          | {:error, String.t()}
  defp handle_args("") do
    dep_check = Sandbox.check_dependencies()
    {:ok, :show_menu, dep_check}
  end

  defp handle_args("exclude " <> rest) do
    pattern = String.trim(rest) |> strip_quotes()

    if pattern == "" do
      {:error,
       "Error: Please provide a command pattern to exclude (e.g., /sandbox exclude \"npm run test:*\")"}
    else
      Sandbox.add_excluded_command(pattern)
      settings_path = local_settings_relative_path()
      {:ok, :excluded, pattern, settings_path}
    end
  end

  defp handle_args("exclude") do
    {:error,
     "Error: Please provide a command pattern to exclude (e.g., /sandbox exclude \"npm run test:*\")"}
  end

  defp handle_args(other) do
    subcommand = other |> String.split(" ") |> hd()
    {:error, "Error: Unknown subcommand \"#{subcommand}\". Available subcommand: exclude"}
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  @spec strip_quotes(String.t()) :: String.t()
  defp strip_quotes(s), do: String.replace(s, ~r/^["']|["']$/, "")

  @spec local_settings_relative_path() :: String.t()
  defp local_settings_relative_path do
    cwd = File.cwd!()

    # Mirror TS: getSettingsFilePathForSource('localSettings') → relative to cwd
    local_path = Config.local_settings_path()

    if local_path do
      Path.relative_to(local_path, cwd)
    else
      ".claude/settings.local.json"
    end
  end
end
