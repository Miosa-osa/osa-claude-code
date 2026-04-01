defmodule ClaudeCode.Constants.OAuth do
  @moduledoc """
  OAuth client IDs, endpoint URLs, and scopes.

  Ported from src/constants/oauth.ts.

  ## Environment selection

  The active configuration is chosen by calling `config/1` with one of
  `:prod` (default), `:staging`, or `:local`.  A custom FedStart base URL
  can be supplied via the `CLAUDE_CODE_CUSTOM_OAUTH_URL` application
  environment key; only URLs in `allowed_oauth_base_urls/0` are accepted.

  The client ID can be overridden via the `CLAUDE_CODE_OAUTH_CLIENT_ID`
  application environment key (e.g. for Xcode integration).
  """

  # ---------------------------------------------------------------------------
  # Scopes
  # ---------------------------------------------------------------------------

  @claude_ai_inference_scope "user:inference"
  @claude_ai_profile_scope "user:profile"
  @console_scope "org:create_api_key"
  @oauth_beta_header "oauth-2025-04-20"

  def claude_ai_inference_scope, do: @claude_ai_inference_scope
  def claude_ai_profile_scope, do: @claude_ai_profile_scope
  def oauth_beta_header, do: @oauth_beta_header

  @doc "OAuth scopes for Console (API key creation)."
  def console_oauth_scopes do
    [@console_scope, @claude_ai_profile_scope]
  end

  @doc "OAuth scopes for Claude.ai subscribers (Pro/Max/Team/Enterprise)."
  def claude_ai_oauth_scopes do
    [
      @claude_ai_profile_scope,
      @claude_ai_inference_scope,
      "user:sessions:claude_code",
      "user:mcp_servers",
      "user:file_upload"
    ]
  end

  @doc """
  Union of all OAuth scopes used in the CLI.

  When logging in, all scopes are requested to handle both Console and
  Claude.ai redirect flows.
  """
  def all_oauth_scopes do
    (console_oauth_scopes() ++ claude_ai_oauth_scopes()) |> Enum.uniq()
  end

  # ---------------------------------------------------------------------------
  # MCP client metadata URL (CIMD / SEP-991)
  # ---------------------------------------------------------------------------

  @mcp_client_metadata_url "https://claude.ai/oauth/claude-code-client-metadata"

  @doc """
  Client ID Metadata Document URL for MCP OAuth (CIMD / SEP-991).

  When an MCP auth server advertises `client_id_metadata_document_supported: true`,
  Claude Code uses this URL as its `client_id` instead of Dynamic Client
  Registration.
  """
  def mcp_client_metadata_url, do: @mcp_client_metadata_url

  # ---------------------------------------------------------------------------
  # Allowed custom OAuth base URLs (FedStart / PubSec deployments only)
  # ---------------------------------------------------------------------------

  @allowed_oauth_base_urls [
    "https://beacon.claude-ai.staging.ant.dev",
    "https://claude.fedstart.com",
    "https://claude-staging.fedstart.com"
  ]

  @doc "Base URLs permitted for the `CLAUDE_CODE_CUSTOM_OAUTH_URL` override."
  def allowed_oauth_base_urls, do: @allowed_oauth_base_urls

  # ---------------------------------------------------------------------------
  # Configs
  # ---------------------------------------------------------------------------

  @type config_type :: :prod | :staging | :local

  @type t :: %{
          base_api_url: String.t(),
          console_authorize_url: String.t(),
          claude_ai_authorize_url: String.t(),
          claude_ai_origin: String.t(),
          token_url: String.t(),
          api_key_url: String.t(),
          roles_url: String.t(),
          console_success_url: String.t(),
          claudeai_success_url: String.t(),
          manual_redirect_url: String.t(),
          client_id: String.t(),
          oauth_file_suffix: String.t(),
          mcp_proxy_url: String.t(),
          mcp_proxy_path: String.t()
        }

  @prod_config %{
    base_api_url: "https://api.anthropic.com",
    console_authorize_url: "https://platform.claude.com/oauth/authorize",
    # Bounces through claude.com/cai/* so CLI sign-ins connect to claude.com
    # visits for attribution. 307s to claude.ai/oauth/authorize in two hops.
    claude_ai_authorize_url: "https://claude.com/cai/oauth/authorize",
    claude_ai_origin: "https://claude.ai",
    token_url: "https://platform.claude.com/v1/oauth/token",
    api_key_url: "https://api.anthropic.com/api/oauth/claude_cli/create_api_key",
    roles_url: "https://api.anthropic.com/api/oauth/claude_cli/roles",
    console_success_url:
      "https://platform.claude.com/buy_credits?returnUrl=/oauth/code/success%3Fapp%3Dclaude-code",
    claudeai_success_url: "https://platform.claude.com/oauth/code/success?app=claude-code",
    manual_redirect_url: "https://platform.claude.com/oauth/code/callback",
    client_id: "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
    oauth_file_suffix: "",
    mcp_proxy_url: "https://mcp-proxy.anthropic.com",
    mcp_proxy_path: "/v1/mcp/{server_id}"
  }

  @staging_config %{
    base_api_url: "https://api-staging.anthropic.com",
    console_authorize_url: "https://platform.staging.ant.dev/oauth/authorize",
    claude_ai_authorize_url: "https://claude-ai.staging.ant.dev/oauth/authorize",
    claude_ai_origin: "https://claude-ai.staging.ant.dev",
    token_url: "https://platform.staging.ant.dev/v1/oauth/token",
    api_key_url: "https://api-staging.anthropic.com/api/oauth/claude_cli/create_api_key",
    roles_url: "https://api-staging.anthropic.com/api/oauth/claude_cli/roles",
    console_success_url:
      "https://platform.staging.ant.dev/buy_credits?returnUrl=/oauth/code/success%3Fapp%3Dclaude-code",
    claudeai_success_url: "https://platform.staging.ant.dev/oauth/code/success?app=claude-code",
    manual_redirect_url: "https://platform.staging.ant.dev/oauth/code/callback",
    client_id: "22422756-60c9-4084-8eb7-27705fd5cf9a",
    oauth_file_suffix: "-staging-oauth",
    mcp_proxy_url: "https://mcp-proxy-staging.anthropic.com",
    mcp_proxy_path: "/v1/mcp/{server_id}"
  }

  @doc "Returns the production OAuth configuration map."
  def prod_config, do: @prod_config

  @doc "Returns the staging OAuth configuration map."
  def staging_config, do: @staging_config

  @doc """
  Builds a local-dev OAuth configuration.

  Reads optional overrides from the environment:
  - `CLAUDE_LOCAL_OAUTH_API_BASE`     (default: `http://localhost:8000`)
  - `CLAUDE_LOCAL_OAUTH_APPS_BASE`    (default: `http://localhost:4000`)
  - `CLAUDE_LOCAL_OAUTH_CONSOLE_BASE` (default: `http://localhost:3000`)
  """
  @spec local_config() :: t()
  def local_config do
    api = (System.get_env("CLAUDE_LOCAL_OAUTH_API_BASE") || "http://localhost:8000") |> String.trim_trailing("/")
    apps = (System.get_env("CLAUDE_LOCAL_OAUTH_APPS_BASE") || "http://localhost:4000") |> String.trim_trailing("/")
    console = (System.get_env("CLAUDE_LOCAL_OAUTH_CONSOLE_BASE") || "http://localhost:3000") |> String.trim_trailing("/")

    %{
      base_api_url: api,
      console_authorize_url: "#{console}/oauth/authorize",
      claude_ai_authorize_url: "#{apps}/oauth/authorize",
      claude_ai_origin: apps,
      token_url: "#{api}/v1/oauth/token",
      api_key_url: "#{api}/api/oauth/claude_cli/create_api_key",
      roles_url: "#{api}/api/oauth/claude_cli/roles",
      console_success_url: "#{console}/buy_credits?returnUrl=/oauth/code/success%3Fapp%3Dclaude-code",
      claudeai_success_url: "#{console}/oauth/code/success?app=claude-code",
      manual_redirect_url: "#{console}/oauth/code/callback",
      client_id: "22422756-60c9-4084-8eb7-27705fd5cf9a",
      oauth_file_suffix: "-local-oauth",
      mcp_proxy_url: "http://localhost:8205",
      mcp_proxy_path: "/v1/toolbox/shttp/mcp/{server_id}"
    }
  end

  @doc """
  Returns the resolved OAuth configuration for the given type.

  Applies `CLAUDE_CODE_CUSTOM_OAUTH_URL` and `CLAUDE_CODE_OAUTH_CLIENT_ID`
  overrides when present.

  Raises `ArgumentError` if `CLAUDE_CODE_CUSTOM_OAUTH_URL` is not in the
  approved allowlist.
  """
  @spec config(config_type()) :: t()
  def config(type \\ :prod) do
    base_cfg =
      case type do
        :local -> local_config()
        :staging -> @staging_config
        :prod -> @prod_config
      end

    base_cfg
    |> apply_custom_oauth_url_override()
    |> apply_client_id_override()
  end

  # Apply CLAUDE_CODE_CUSTOM_OAUTH_URL override (FedStart/PubSec only).
  defp apply_custom_oauth_url_override(cfg) do
    case System.get_env("CLAUDE_CODE_CUSTOM_OAUTH_URL") do
      nil ->
        cfg

      raw ->
        base = String.trim_trailing(raw, "/")

        unless base in @allowed_oauth_base_urls do
          raise ArgumentError, "CLAUDE_CODE_CUSTOM_OAUTH_URL is not an approved endpoint."
        end

        Map.merge(cfg, %{
          base_api_url: base,
          console_authorize_url: "#{base}/oauth/authorize",
          claude_ai_authorize_url: "#{base}/oauth/authorize",
          claude_ai_origin: base,
          token_url: "#{base}/v1/oauth/token",
          api_key_url: "#{base}/api/oauth/claude_cli/create_api_key",
          roles_url: "#{base}/api/oauth/claude_cli/roles",
          console_success_url: "#{base}/oauth/code/success?app=claude-code",
          claudeai_success_url: "#{base}/oauth/code/success?app=claude-code",
          manual_redirect_url: "#{base}/oauth/code/callback",
          oauth_file_suffix: "-custom-oauth"
        })
    end
  end

  # Apply CLAUDE_CODE_OAUTH_CLIENT_ID override (e.g. Xcode integration).
  defp apply_client_id_override(cfg) do
    case System.get_env("CLAUDE_CODE_OAUTH_CLIENT_ID") do
      nil -> cfg
      id -> Map.put(cfg, :client_id, id)
    end
  end

  @doc """
  Returns the OAuth file suffix for a given config type.

  - `:prod` → `""`
  - `:staging` → `"-staging-oauth"`
  - `:local` → `"-local-oauth"`
  - `CLAUDE_CODE_CUSTOM_OAUTH_URL` set → `"-custom-oauth"`
  """
  @spec file_suffix_for_oauth_config(config_type()) :: String.t()
  def file_suffix_for_oauth_config(type \\ :prod) do
    if System.get_env("CLAUDE_CODE_CUSTOM_OAUTH_URL") do
      "-custom-oauth"
    else
      case type do
        :local -> "-local-oauth"
        :staging -> "-staging-oauth"
        :prod -> ""
      end
    end
  end
end
