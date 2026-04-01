defmodule ClaudeCode.Bridge.Config do
  @moduledoc """
  Shared bridge auth/URL resolution.

  Ported from: src/bridge/bridgeConfig.ts

  Consolidates the ant-only `CLAUDE_BRIDGE_*` dev overrides and the real
  OAuth store/config resolution into a single place.

  Two layers:
  - `*_override/0` returns the ant-only environment variable (or `nil`).
  - Non-override versions fall through to the real OAuth store/config.

  Callers that compose with a different auth source (e.g. daemon workers
  using IPC auth) use the override getters directly.
  """

  @doc """
  Ant-only dev override: `CLAUDE_BRIDGE_OAUTH_TOKEN`, else `nil`.
  """
  @spec token_override() :: String.t() | nil
  def token_override do
    if System.get_env("USER_TYPE") == "ant" do
      System.get_env("CLAUDE_BRIDGE_OAUTH_TOKEN")
    end
  end

  @doc """
  Ant-only dev override: `CLAUDE_BRIDGE_BASE_URL`, else `nil`.
  """
  @spec base_url_override() :: String.t() | nil
  def base_url_override do
    if System.get_env("USER_TYPE") == "ant" do
      System.get_env("CLAUDE_BRIDGE_BASE_URL")
    end
  end

  @doc """
  Access token for bridge API calls: dev override first, then the OAuth
  keychain. `nil` means "not logged in".
  """
  @spec get_access_token() :: String.t() | nil
  def get_access_token do
    token_override() || ClaudeCode.Auth.get_claude_ai_oauth_tokens()[:access_token]
  end

  @doc """
  Base URL for bridge API calls: dev override first, then the production
  OAuth config. Always returns a URL string.
  """
  @spec get_base_url() :: String.t()
  def get_base_url do
    base_url_override() || ClaudeCode.OAuth.base_api_url()
  end
end
