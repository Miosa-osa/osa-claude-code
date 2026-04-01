defmodule ClaudeCode.Services.Api.Grove do
  @moduledoc """
  Grove API client — privacy/telemetry (training-data consent) settings.

  Grove is Anthropic's feature for giving users control over whether their
  conversations are used for model training (the "Help improve Claude" setting
  in claude.ai).

  This module is called by `ClaudeCode.Commands.PrivacySettings` to:

    1. Check whether the current user qualifies for Grove (`qualified?/0`)
    2. Fetch the current Grove settings (`get_settings/0`)
    3. Fetch the Grove notice configuration (`get_notice_config/0`)
    4. Update the `grove_enabled` flag (`update_settings/1`)

  ## Stub behaviour

  In this port the actual Grove HTTP endpoints are not yet implemented.
  All functions delegate to injectable application-environment callbacks so
  tests and alternative backends can override them.  When no callback is
  configured the functions return safe defaults:

    * `qualified?/0` — `false` (user is not enrolled; show fallback URL)
    * `get_settings/0` — `{:ok, %{grove_enabled: nil}}` (first-time state)
    * `get_notice_config/0` — `{:ok, %{domain_excluded: nil}}`
    * `update_settings/1` — `{:ok, settings}` (echo input)

  To wire in a real implementation set the corresponding application env key
  (see each function for the key name).
  """

  require Logger

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Return `true` if the current account is enrolled for Grove, `false` if not,
  or `{:error, reason}` on a network/auth failure.

  Configured via `Application.get_env(:claude_code, :grove_qualified_fn)`.
  The callback must be a 0-arity function returning `true | false | {:error, term()}`.
  """
  @spec qualified?() :: boolean() | {:error, term()}
  def qualified? do
    case Application.get_env(:claude_code, :grove_qualified_fn) do
      f when is_function(f, 0) ->
        f.()

      _ ->
        Logger.debug("[Grove] qualified? — no callback configured, returning false")
        false
    end
  end

  @doc """
  Fetch the current Grove settings for the authenticated user.

  Returns `{:ok, settings}` where `settings` is a map that may contain:

    * `:grove_enabled` — `true | false | nil` (nil = not yet set)
    * `:updated_at`    — ISO-8601 timestamp string (optional)

  Configured via `Application.get_env(:claude_code, :grove_get_settings_fn)`.
  """
  @spec get_settings() :: {:ok, map()} | {:error, term()}
  def get_settings do
    case Application.get_env(:claude_code, :grove_get_settings_fn) do
      f when is_function(f, 0) ->
        f.()

      _ ->
        Logger.debug("[Grove] get_settings — no callback configured, returning default")
        {:ok, %{grove_enabled: nil}}
    end
  end

  @doc """
  Fetch the Grove notice configuration (display copy, domain exclusion flags).

  Returns `{:ok, config}` where `config` may contain:

    * `:domain_excluded` — `true | false | nil`

  Configured via `Application.get_env(:claude_code, :grove_get_notice_config_fn)`.
  """
  @spec get_notice_config() :: {:ok, map()} | {:error, term()}
  def get_notice_config do
    case Application.get_env(:claude_code, :grove_get_notice_config_fn) do
      f when is_function(f, 0) ->
        f.()

      _ ->
        Logger.debug("[Grove] get_notice_config — no callback configured, returning default")
        {:ok, %{domain_excluded: nil}}
    end
  end

  @doc """
  Update Grove settings for the current user.

  `settings` is a map with any subset of updatable keys, e.g.
  `%{grove_enabled: true}`.

  Returns `{:ok, updated_settings}` or `{:error, reason}`.

  Configured via `Application.get_env(:claude_code, :grove_update_settings_fn)`.
  The callback must be a 1-arity function accepting the settings map.
  """
  @spec update_settings(map()) :: {:ok, map()} | {:error, term()}
  def update_settings(settings) when is_map(settings) do
    case Application.get_env(:claude_code, :grove_update_settings_fn) do
      f when is_function(f, 1) ->
        f.(settings)

      _ ->
        Logger.debug("[Grove] update_settings — no callback configured, echoing input")
        {:ok, settings}
    end
  end
end
