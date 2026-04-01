defmodule ClaudeCode.Entrypoints.SandboxTypes do
  @moduledoc """
  Sandbox configuration types for the Claude Code Agent SDK.

  Ported from: src/entrypoints/sandboxTypes.ts

  This module is the single source of truth for sandbox configuration shapes.
  Both the SDK layer and the settings validation layer import from here.

  ## Sandbox architecture

  The sandbox constrains what a running agent session can do at the OS level.
  Three sub-configurations compose into a `t:sandbox_settings/0` map:

  - **Network** (`t:sandbox_network_config/0`) — which hostnames / sockets /
    ports are reachable and how traffic is proxied.
  - **Filesystem** (`t:sandbox_filesystem_config/0`) — fine-grained read/write
    allow/deny lists layered on top of the permission-rule system.
  - **Ignore-violations** — per-tool override map that silences sandbox
    violations for specific patterns (advanced / managed-settings use).

  ## Usage

      alias ClaudeCode.Entrypoints.SandboxTypes

      settings = SandboxTypes.new_sandbox_settings(%{enabled: true})
      :ok = SandboxTypes.validate_sandbox_settings(settings)
  """

  # ── Network config ─────────────────────────────────────────────────────────────

  @typedoc """
  Network isolation configuration for the sandbox.

  - `allowed_domains` — hostnames the sandbox may reach.
  - `allow_managed_domains_only` — when `true` (managed settings), only domains
    from the managed allow list are consulted; user/project/local domains are
    ignored.  Deny rules still apply from all sources.
  - `allow_unix_sockets` — macOS only: Unix socket paths to allow.
  - `allow_all_unix_sockets` — disable Unix socket blocking on all platforms.
  - `allow_local_binding` — permit the process to bind on localhost.
  - `http_proxy_port` — outbound HTTP proxy port.
  - `socks_proxy_port` — outbound SOCKS proxy port.
  """
  @type sandbox_network_config :: %{
          optional(:allowed_domains) => [String.t()],
          optional(:allow_managed_domains_only) => boolean(),
          optional(:allow_unix_sockets) => [String.t()],
          optional(:allow_all_unix_sockets) => boolean(),
          optional(:allow_local_binding) => boolean(),
          optional(:http_proxy_port) => non_neg_integer(),
          optional(:socks_proxy_port) => non_neg_integer()
        }

  # ── Filesystem config ──────────────────────────────────────────────────────────

  @typedoc """
  Filesystem isolation configuration for the sandbox.

  Fields are merged with permission-rule allow/deny lists.

  - `allow_write` — additional paths the sandbox may write.
  - `deny_write` — additional paths the sandbox may not write.
  - `deny_read` — additional paths the sandbox may not read.
  - `allow_read` — paths re-allowed inside `deny_read` regions (takes precedence).
  - `allow_managed_read_paths_only` — when `true` (managed settings), only
    `allow_read` paths from `policySettings` are used.
  """
  @type sandbox_filesystem_config :: %{
          optional(:allow_write) => [String.t()],
          optional(:deny_write) => [String.t()],
          optional(:deny_read) => [String.t()],
          optional(:allow_read) => [String.t()],
          optional(:allow_managed_read_paths_only) => boolean()
        }

  # ── Ignore violations ─────────────────────────────────────────────────────────

  @typedoc """
  Per-tool violation suppression map.

  Keys are tool names (e.g. `"Bash"`), values are lists of pattern strings.
  When a sandbox violation matches a listed pattern for that tool it is
  silently ignored rather than blocking the operation.
  """
  @type sandbox_ignore_violations :: %{String.t() => [String.t()]}

  # ── Sandbox settings ──────────────────────────────────────────────────────────

  @typedoc """
  Top-level sandbox settings.

  - `enabled` — activate the sandbox (default `false`).
  - `fail_if_unavailable` — exit with an error at startup when the sandbox is
    requested but cannot start.  When `false` (default), a warning is shown and
    commands run unsandboxed.
  - `auto_allow_bash_if_sandboxed` — automatically grant Bash permission when a
    sandbox is active.
  - `allow_unsandboxed_commands` — allow `dangerouslyDisableSandbox: true` on
    individual tool calls (default `true`).
  - `network` — network isolation configuration.
  - `filesystem` — filesystem isolation configuration.
  - `ignore_violations` — per-tool violation suppression map.
  - `enable_weaker_nested_sandbox` — allow a weaker sandbox in nested contexts.
  - `enable_weaker_network_isolation` — macOS only: allow `com.apple.trustd.agent`
    access (**reduces security**).
  - `excluded_commands` — Bash commands exempted from sandboxing.
  - `ripgrep` — custom ripgrep configuration for bundled ripgrep support.
  """
  @type sandbox_settings :: %{
          optional(:enabled) => boolean(),
          optional(:fail_if_unavailable) => boolean(),
          optional(:auto_allow_bash_if_sandboxed) => boolean(),
          optional(:allow_unsandboxed_commands) => boolean(),
          optional(:network) => sandbox_network_config() | nil,
          optional(:filesystem) => sandbox_filesystem_config() | nil,
          optional(:ignore_violations) => sandbox_ignore_violations(),
          optional(:enable_weaker_nested_sandbox) => boolean(),
          optional(:enable_weaker_network_isolation) => boolean(),
          optional(:excluded_commands) => [String.t()],
          optional(:ripgrep) => %{
            required(:command) => String.t(),
            optional(:args) => [String.t()]
          }
        }

  # ── Constructors ──────────────────────────────────────────────────────────────

  @doc """
  Create a new `t:sandbox_settings/0` map from the given fields.

  Accepts atom-keyed or string-keyed maps and normalises to atom keys.
  """
  @spec new_sandbox_settings(map()) :: sandbox_settings()
  def new_sandbox_settings(fields \\ %{}) do
    normalise_keys(fields)
  end

  @doc """
  Create a new `t:sandbox_network_config/0` map from the given fields.
  """
  @spec new_network_config(map()) :: sandbox_network_config()
  def new_network_config(fields \\ %{}) do
    normalise_keys(fields)
  end

  @doc """
  Create a new `t:sandbox_filesystem_config/0` map from the given fields.
  """
  @spec new_filesystem_config(map()) :: sandbox_filesystem_config()
  def new_filesystem_config(fields \\ %{}) do
    normalise_keys(fields)
  end

  # ── Validation ─────────────────────────────────────────────────────────────────

  @doc """
  Validate a `t:sandbox_settings/0` map.

  Returns `:ok` when the shape is valid, `{:error, [reason]}` otherwise.
  """
  @spec validate_sandbox_settings(map()) :: :ok | {:error, [String.t()]}
  def validate_sandbox_settings(settings) when is_map(settings) do
    errors =
      []
      |> validate_boolean_field(settings, :enabled)
      |> validate_boolean_field(settings, :fail_if_unavailable)
      |> validate_boolean_field(settings, :auto_allow_bash_if_sandboxed)
      |> validate_boolean_field(settings, :allow_unsandboxed_commands)
      |> validate_boolean_field(settings, :enable_weaker_nested_sandbox)
      |> validate_boolean_field(settings, :enable_weaker_network_isolation)
      |> validate_string_list_field(settings, :excluded_commands)
      |> validate_sub_map(settings, :network)
      |> validate_sub_map(settings, :filesystem)

    case errors do
      [] -> :ok
      _ -> {:error, Enum.reverse(errors)}
    end
  end

  def validate_sandbox_settings(_), do: {:error, ["sandbox_settings must be a map"]}

  # ── Private helpers ────────────────────────────────────────────────────────────

  defp normalise_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(k) -> {String.to_atom(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp validate_boolean_field(errors, map, key) do
    case Map.fetch(map, key) do
      {:ok, v} when is_boolean(v) -> errors
      {:ok, _} -> ["#{key} must be a boolean" | errors]
      :error -> errors
    end
  end

  defp validate_string_list_field(errors, map, key) do
    case Map.fetch(map, key) do
      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: errors,
          else: ["#{key} must be a list of strings" | errors]

      {:ok, _} ->
        ["#{key} must be a list" | errors]

      :error ->
        errors
    end
  end

  defp validate_sub_map(errors, map, key) do
    case Map.fetch(map, key) do
      {:ok, nil} -> errors
      {:ok, v} when is_map(v) -> errors
      {:ok, _} -> ["#{key} must be a map or nil" | errors]
      :error -> errors
    end
  end
end
