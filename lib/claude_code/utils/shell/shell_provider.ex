defmodule ClaudeCode.Utils.Shell.ShellProvider do
  @moduledoc """
  Shell provider type definitions and constants.

  Ported from `src/utils/shell/shellProvider.ts`.

  Defines the `ShellProvider` behaviour that concrete shell implementations
  (bash, PowerShell) must implement. Each provider knows how to:

  * Build the full exec command string (wrapping in eval, sourcing snapshot, etc.)
  * Return spawn arguments (e.g. `["-c", "-l", cmd]` for bash)
  * Return environment overrides for the shell type

  ## Shell types

  The two supported shell types are `:bash` and `:powershell`. The default
  hook shell is `:bash` on all platforms (Windows users are NOT automatically
  switched to PowerShell — that would break existing bash hook configurations).
  """

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type shell_type :: :bash | :powershell

  @type exec_command_opts :: %{
          required(:id) => integer() | String.t(),
          optional(:sandbox_tmp_dir) => String.t(),
          required(:use_sandbox) => boolean()
        }

  @type exec_command_result :: %{
          command_string: String.t(),
          cwd_file_path: String.t()
        }

  # ---------------------------------------------------------------------------
  # Constants
  # ---------------------------------------------------------------------------

  @shell_types [:bash, :powershell]
  @default_hook_shell :bash

  @doc "All supported shell type atoms."
  @spec shell_types() :: [shell_type()]
  def shell_types, do: @shell_types

  @doc "The default shell type used for hooks (`:bash` on all platforms)."
  @spec default_hook_shell() :: shell_type()
  def default_hook_shell, do: @default_hook_shell

  # ---------------------------------------------------------------------------
  # Behaviour
  # ---------------------------------------------------------------------------

  @doc """
  Behaviour for shell provider implementations.

  Implementations must provide the three callback functions:

  * `build_exec_command/3` — construct the full command string to pass to the
    shell, wrapping in eval, sourcing snapshot and env scripts, etc.
  * `get_spawn_args/2` — return the argument list for `System.cmd/3` or
    `:os.cmd/1`, e.g. `["-c", "-l", command_string]` for bash.
  * `get_environment_overrides/2` — return extra environment variable bindings
    (e.g. tmux socket variables for bash).
  """
  @callback type(t :: term()) :: shell_type()
  @callback shell_path(t :: term()) :: String.t()
  @callback detached(t :: term()) :: boolean()
  @callback build_exec_command(t :: term(), command :: String.t(), opts :: exec_command_opts()) ::
              {:ok, exec_command_result()} | {:error, String.t()}
  @callback get_spawn_args(t :: term(), command_string :: String.t()) :: [String.t()]
  @callback get_environment_overrides(t :: term(), command :: String.t()) ::
              {:ok, %{String.t() => String.t()}} | {:error, String.t()}
end
