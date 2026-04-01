defmodule ClaudeCode.Utils.Swarm.SpawnUtils do
  @moduledoc """
  Shared utilities for spawning teammates across different backends.

  Ported from: src/utils/swarm/spawnUtils.ts

  ## Responsibilities

  - Determine the correct binary path for spawning teammate processes
    (respects `CLAUDE_CODE_TEAMMATE_COMMAND` env override).
  - Build CLI flags to propagate from the leader to each spawned teammate
    (permission mode, model, settings path, plugins, teammate mode).
  - Build the `env KEY=VALUE ...` prefix string for `sendCommandToPane` so
    tmux/iTerm2 teammates inherit critical environment variables.
  """

  require Logger

  alias ClaudeCode.Utils.Swarm.Constants

  @teammate_env_vars ~w(
    CLAUDE_CODE_USE_BEDROCK
    CLAUDE_CODE_USE_VERTEX
    CLAUDE_CODE_USE_FOUNDRY
    ANTHROPIC_BASE_URL
    CLAUDE_CONFIG_DIR
    CLAUDE_CODE_REMOTE
    CLAUDE_CODE_REMOTE_MEMORY_DIR
    HTTPS_PROXY
    https_proxy
    HTTP_PROXY
    http_proxy
    NO_PROXY
    no_proxy
    SSL_CERT_FILE
    NODE_EXTRA_CA_CERTS
    REQUESTS_CA_BUNDLE
    CURL_CA_BUNDLE
  )

  # ── Command resolution ──────────────────────────────────────────────────

  @doc """
  Return the command used to spawn teammate processes.

  Checks `CLAUDE_CODE_TEAMMATE_COMMAND` first; falls back to the current
  Elixir executable path.
  """
  @spec get_teammate_command() :: String.t()
  def get_teammate_command do
    System.get_env(Constants.teammate_command_env_var()) ||
      System.find_executable("claude_code") ||
      :erts_misc.progname()
  end

  # ── CLI flag propagation ────────────────────────────────────────────────

  @doc """
  Build a string of CLI flags to pass to spawned teammate processes.

  Propagates:
  - `--dangerously-skip-permissions` / `--permission-mode acceptEdits`
  - `--model <model>` if a model override is active
  - `--settings <path>` if `--settings` was passed to the leader
  - `--plugin-dir <dir>` for each inline plugin
  - `--teammate-mode <mode>` always
  - `--chrome` / `--no-chrome` if set

  ## Options

  - `:plan_mode_required` — if true, bypass-permissions is NOT propagated
  - `:permission_mode` — the leader's current permission mode atom
  - `:model_override` — explicit model string to propagate
  - `:settings_path` — path to settings file
  - `:inline_plugins` — list of plugin directory paths
  - `:teammate_mode` — `"auto"` | `"tmux"` | `"in-process"`
  - `:chrome_flag` — `true` | `false` | `nil`
  """
  @spec build_inherited_cli_flags(keyword()) :: String.t()
  def build_inherited_cli_flags(opts \\ []) do
    plan_mode_required = Keyword.get(opts, :plan_mode_required, false)
    permission_mode = Keyword.get(opts, :permission_mode)
    model_override = Keyword.get(opts, :model_override)
    settings_path = Keyword.get(opts, :settings_path)
    inline_plugins = Keyword.get(opts, :inline_plugins, [])
    teammate_mode = Keyword.get(opts, :teammate_mode, "auto")
    chrome_flag = Keyword.get(opts, :chrome_flag)

    flags = []

    # Permission mode propagation
    flags =
      cond do
        plan_mode_required ->
          # Don't inherit bypass_permissions when plan mode is required
          flags

        permission_mode == :bypass_permissions ->
          flags ++ ["--dangerously-skip-permissions"]

        permission_mode == :accept_edits ->
          flags ++ ["--permission-mode acceptEdits"]

        true ->
          flags
      end

    # Model override
    flags =
      if model_override do
        flags ++ ["--model #{shell_quote(model_override)}"]
      else
        flags
      end

    # Settings path
    flags =
      if settings_path do
        flags ++ ["--settings #{shell_quote(settings_path)}"]
      else
        flags
      end

    # Inline plugins
    flags =
      Enum.reduce(inline_plugins, flags, fn plugin_dir, acc ->
        acc ++ ["--plugin-dir #{shell_quote(plugin_dir)}"]
      end)

    # Teammate mode
    flags = flags ++ ["--teammate-mode #{teammate_mode}"]

    # Chrome flag
    flags =
      cond do
        chrome_flag == true -> flags ++ ["--chrome"]
        chrome_flag == false -> flags ++ ["--no-chrome"]
        true -> flags
      end

    Enum.join(flags, " ")
  end

  # ── Env var string ─────────────────────────────────────────────────────

  @doc """
  Build the `env KEY=VALUE ...` string for teammate spawn commands.

  Always includes `CLAUDECODE=1` and `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`.
  Forwards any of the known provider/proxy/config env vars that are set in
  the current process.
  """
  @spec build_inherited_env_vars() :: String.t()
  def build_inherited_env_vars do
    base = ["CLAUDECODE=1", "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1"]

    forwarded =
      @teammate_env_vars
      |> Enum.flat_map(fn key ->
        case System.get_env(key) do
          nil -> []
          "" -> []
          value -> ["#{key}=#{shell_quote(value)}"]
        end
      end)

    Enum.join(base ++ forwarded, " ")
  end

  # ── Private ────────────────────────────────────────────────────────────

  # Minimal single-argument shell quoting: wraps in single quotes and escapes
  # any embedded single quotes.
  defp shell_quote(value) do
    escaped = String.replace(value, "'", "'\\''")
    "'#{escaped}'"
  end
end
