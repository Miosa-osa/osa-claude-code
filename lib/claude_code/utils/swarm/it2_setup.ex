defmodule ClaudeCode.Utils.Swarm.It2Setup do
  @moduledoc """
  Helpers for installing and verifying the `it2` CLI tool.

  Ported from: src/utils/swarm/backends/it2Setup.ts

  ## Purpose

  When the user is running inside iTerm2 but hasn't installed `it2`, Claude
  Code can offer to install it automatically.  This module provides:

  - Python package manager detection (uv > pipx > pip)
  - `it2` installation via the detected manager
  - Verification that `it2` can communicate with the iTerm2 Python API
  - Preference storage (prefer tmux / setup complete flags)
  """

  require Logger

  @type python_package_manager :: :uvx | :pipx | :pip
  @type install_result :: %{
          required(:success) => boolean(),
          optional(:error) => String.t() | nil,
          optional(:package_manager) => python_package_manager() | nil
        }
  @type verify_result :: %{
          required(:success) => boolean(),
          optional(:error) => String.t() | nil,
          optional(:needs_python_api_enabled) => boolean()
        }

  # ── Package manager detection ───────────────────────────────────────────

  @doc """
  Detect which Python package manager is available.

  Checks in order: uv, pipx, pip/pip3.
  Returns the manager atom, or nil if none found.
  """
  @spec detect_python_package_manager() :: python_package_manager() | nil
  def detect_python_package_manager do
    cond do
      System.find_executable("uv") != nil ->
        Logger.debug("[it2Setup] Found uv (will use uv tool install)")
        :uvx

      System.find_executable("pipx") != nil ->
        Logger.debug("[it2Setup] Found pipx package manager")
        :pipx

      System.find_executable("pip") != nil ->
        Logger.debug("[it2Setup] Found pip package manager")
        :pip

      System.find_executable("pip3") != nil ->
        Logger.debug("[it2Setup] Found pip3 package manager")
        :pip

      true ->
        Logger.debug("[it2Setup] No Python package manager found")
        nil
    end
  end

  @doc "Check if the it2 CLI is installed and in PATH."
  @spec is_it2_cli_available?() :: boolean()
  def is_it2_cli_available? do
    System.find_executable("it2") != nil
  end

  # ── Installation ─────────────────────────────────────────────────────────

  @doc """
  Install the `it2` CLI using the detected package manager.
  """
  @spec install_it2(python_package_manager()) :: install_result()
  def install_it2(package_manager) do
    Logger.debug("[it2Setup] Installing it2 using #{package_manager}")

    home_dir = System.get_env("HOME", System.tmp_dir!())

    result =
      case package_manager do
        :uvx ->
          System.cmd("uv", ["tool", "install", "it2"],
            cd: home_dir,
            stderr_to_stdout: true
          )

        :pipx ->
          System.cmd("pipx", ["install", "it2"],
            cd: home_dir,
            stderr_to_stdout: true
          )

        :pip ->
          case System.cmd("pip", ["install", "--user", "it2"],
                 cd: home_dir,
                 stderr_to_stdout: true
               ) do
            {_, 0} = ok ->
              ok

            _ ->
              System.cmd("pip3", ["install", "--user", "it2"],
                cd: home_dir,
                stderr_to_stdout: true
              )
          end
      end

    case result do
      {_, 0} ->
        Logger.debug("[it2Setup] it2 installed successfully")
        %{success: true, package_manager: package_manager}

      {output, _code} ->
        error = String.trim(output)
        Logger.warning("[it2Setup] Failed to install it2: #{error}")
        %{success: false, error: error, package_manager: package_manager}
    end
  end

  # ── Verification ─────────────────────────────────────────────────────────

  @doc """
  Verify that `it2` is installed and can communicate with the iTerm2 Python API.
  """
  @spec verify_it2_setup() :: verify_result()
  def verify_it2_setup do
    Logger.debug("[it2Setup] Verifying it2 setup...")

    unless is_it2_cli_available?() do
      return(%{success: false, error: "it2 CLI is not installed or not in PATH"})
    end

    case System.cmd("it2", ["session", "list"], stderr_to_stdout: true) do
      {_, 0} ->
        Logger.debug("[it2Setup] it2 setup verified successfully")
        %{success: true}

      {output, _} ->
        stderr = String.downcase(output)

        if Enum.any?(
             ["api", "python", "connection refused", "not enabled"],
             &String.contains?(stderr, &1)
           ) do
          Logger.debug("[it2Setup] Python API not enabled in iTerm2")

          %{
            success: false,
            error: "Python API not enabled in iTerm2 preferences",
            needs_python_api_enabled: true
          }
        else
          %{success: false, error: String.trim(output)}
        end
    end
  end

  @doc "Return instructions for enabling the iTerm2 Python API."
  @spec get_python_api_instructions() :: [String.t()]
  def get_python_api_instructions do
    [
      "Almost done! Enable the Python API in iTerm2:",
      "",
      "  iTerm2 → Settings → General → Magic → Enable Python API",
      "",
      "After enabling, you may need to restart iTerm2."
    ]
  end

  # ── Preference persistence ───────────────────────────────────────────────

  @doc "Mark that it2 setup has been completed, preventing future prompts."
  @spec mark_it2_setup_complete() :: :ok
  def mark_it2_setup_complete do
    Application.put_env(:claude_code, :iterm2_it2_setup_complete, true)
    Logger.debug("[it2Setup] Marked it2 setup as complete")
    :ok
  end

  @doc "Set whether the user prefers tmux over iTerm2 split panes."
  @spec set_prefer_tmux_over_iterm2(boolean()) :: :ok
  def set_prefer_tmux_over_iterm2(prefer) do
    Application.put_env(:claude_code, :prefer_tmux_over_iterm2, prefer)
    Logger.debug("[it2Setup] Set prefer_tmux_over_iterm2 = #{prefer}")
    :ok
  end

  @doc "Check if the user prefers tmux over iTerm2."
  @spec get_prefer_tmux_over_iterm2() :: boolean()
  def get_prefer_tmux_over_iterm2 do
    Application.get_env(:claude_code, :prefer_tmux_over_iterm2, false) == true
  end

  # Avoid pattern-match warning for the early-return pattern
  defp return(value), do: value
end
