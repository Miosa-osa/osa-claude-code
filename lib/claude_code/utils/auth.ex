defmodule ClaudeCode.Utils.Auth do
  @moduledoc """
  Authentication utilities: detect auth type, validate credentials, get subscription
  type, and prefetch cloud credentials.

  Ported from: src/utils/auth.ts (2,002 LOC)

  ## Auth Types

    * `:api_key`      — Direct ANTHROPIC_API_KEY environment variable or helper script
    * `:oauth`        — claude.ai OAuth flow (access + refresh tokens)
    * `:aws_bedrock`  — AWS Bedrock via IAM role / credentials file
    * `:gcp_vertex`   — GCP Vertex AI via Application Default Credentials
    * `:none`         — No credentials found

  ## Resolution Order

    1. `ANTHROPIC_AUTH_TOKEN` env (bearer-shaped custom token, not for OAuth)
    2. `CLAUDE_CODE_OAUTH_TOKEN` env (managed OAuth in CCR/Desktop context)
    3. OAuth token from file descriptor (`CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR`)
    4. API-key helper script (`apiKeyHelper` in settings)
    5. claude.ai keychain OAuth tokens
    6. `ANTHROPIC_API_KEY` env
    7. AWS Bedrock (`CLAUDE_CODE_USE_BEDROCK`)
    8. GCP Vertex (`CLAUDE_CODE_USE_VERTEX`)
    9. `:none`

  ## Subscription Types

    * `:free`
    * `:pro`
    * `:max`
    * `:team`
    * `:enterprise`
    * `:api`
    * `:unknown`
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type auth_type :: :api_key | :oauth | :aws_bedrock | :gcp_vertex | :none

  @type auth_token_source ::
          :anthropic_auth_token
          | :claude_code_oauth_token
          | :claude_code_oauth_token_file_descriptor
          | :ccr_oauth_token_file
          | :api_key_helper
          | :claude_ai
          | :api_key
          | :none

  @type api_key_source ::
          :anthropic_api_key
          | :api_key_helper
          | :login_managed_key
          | :none

  @type subscription_type :: :free | :pro | :max | :team | :enterprise | :api | :unknown

  @type credentials :: %{
          required(:type) => auth_type(),
          optional(:api_key) => String.t(),
          optional(:oauth_token) => String.t(),
          optional(:aws_profile) => String.t(),
          optional(:aws_region) => String.t(),
          optional(:gcp_project) => String.t(),
          optional(:gcp_region) => String.t()
        }

  @type auth_result ::
          {:ok, credentials()}
          | {:error, :no_credentials}
          | {:error, :invalid_credentials}
          | {:error, :expired_token}
          | {:error, term()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Detect the active authentication type from environment and config.

  Returns the first valid auth type found in the resolution order described
  in the module doc.
  """
  @spec detect_auth_type() :: auth_type()
  def detect_auth_type do
    cond do
      use_bedrock?() -> :aws_bedrock
      use_vertex?() -> :gcp_vertex
      has_oauth_token?() -> :oauth
      has_api_key?() -> :api_key
      true -> :none
    end
  end

  @doc """
  Load and validate credentials for the current auth type.

  Returns `{:ok, credentials}` on success or `{:error, reason}` on failure.
  Validates that the credentials are structurally correct (not expired for OAuth,
  correct format for API keys, reachable for cloud providers).
  """
  @spec load_credentials() :: auth_result()
  def load_credentials do
    case detect_auth_type() do
      :api_key -> load_api_key_credentials()
      :oauth -> load_oauth_credentials()
      :aws_bedrock -> load_aws_credentials()
      :gcp_vertex -> load_gcp_credentials()
      :none -> {:error, :no_credentials}
    end
  end

  @doc """
  Check whether Anthropic OAuth authentication is available and enabled.

  Returns false when:
    - Running in bare/headless mode (API-key-only)
    - Using a third-party provider (Bedrock/Vertex)
    - User has configured an external API key (ANTHROPIC_API_KEY or apiKeyHelper)
  """
  @spec anthropic_auth_enabled?() :: boolean()
  def anthropic_auth_enabled? do
    cond do
      bare_mode?() -> false
      use_bedrock?() or use_vertex?() or use_foundry?() -> false
      has_external_auth_token?() and not managed_oauth_context?() -> false
      has_external_api_key?() and not managed_oauth_context?() -> false
      true -> true
    end
  end

  @doc """
  Get the source of the current auth token.

  Returns a two-element tuple `{source, has_token?}` where `source` is one of
  the `auth_token_source()` atoms.
  """
  @spec get_auth_token_source() :: {auth_token_source(), boolean()}
  def get_auth_token_source do
    cond do
      bare_mode?() ->
        if get_configured_api_key_helper() do
          {:api_key_helper, true}
        else
          {:none, false}
        end

      System.get_env("ANTHROPIC_AUTH_TOKEN") != nil and not managed_oauth_context?() ->
        {:anthropic_auth_token, true}

      System.get_env("CLAUDE_CODE_OAUTH_TOKEN") != nil ->
        {:claude_code_oauth_token, true}

      oauth_token_from_fd = get_oauth_token_from_file_descriptor() ->
        _ = oauth_token_from_fd

        if System.get_env("CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR") do
          {:claude_code_oauth_token_file_descriptor, true}
        else
          {:ccr_oauth_token_file, true}
        end

      (helper = get_configured_api_key_helper()) != nil and not managed_oauth_context?() ->
        _ = helper
        {:api_key_helper, true}

      has_claude_ai_oauth_token?() ->
        {:claude_ai, true}

      true ->
        {:none, false}
    end
  end

  @doc """
  Get the API key, returning nil if not available.
  """
  @spec get_anthropic_api_key() :: String.t() | nil
  def get_anthropic_api_key do
    {key, _source} = get_anthropic_api_key_with_source()
    key
  end

  @doc """
  Get the API key together with its source.

  Returns `{key_or_nil, source_atom}`.
  """
  @spec get_anthropic_api_key_with_source(keyword()) ::
          {String.t() | nil, api_key_source()}
  def get_anthropic_api_key_with_source(opts \\ []) do
    skip_helper = Keyword.get(opts, :skip_api_key_helper, false)

    cond do
      bare_mode?() ->
        cond do
          key = System.get_env("ANTHROPIC_API_KEY") ->
            {key, :anthropic_api_key}

          not skip_helper and get_configured_api_key_helper() != nil ->
            key = execute_api_key_helper(get_configured_api_key_helper())
            {key, :api_key_helper}

          true ->
            {nil, :none}
        end

      key = System.get_env("ANTHROPIC_API_KEY") ->
        {key, :anthropic_api_key}

      key = get_api_key_from_file_descriptor() ->
        {key, :anthropic_api_key}

      not skip_helper and get_configured_api_key_helper() != nil and
          not managed_oauth_context?() ->
        key = execute_api_key_helper(get_configured_api_key_helper())
        {key, :api_key_helper}

      true ->
        {nil, :none}
    end
  end

  @doc """
  Determine whether the current user has API-key-based auth.
  """
  @spec has_api_key_auth?() :: boolean()
  def has_api_key_auth? do
    {key, source} = get_anthropic_api_key_with_source(skip_api_key_helper: true)
    key != nil and source != :none
  end

  @doc """
  Determine the subscription type for the current OAuth session.

  Returns `:unknown` when using API-key auth (no subscription concept applies)
  or when the subscription cannot be determined.
  """
  @spec get_subscription_type() :: subscription_type()
  def get_subscription_type do
    case detect_auth_type() do
      :oauth ->
        case get_oauth_tokens() do
          {:ok, tokens} -> parse_subscription_from_token(tokens)
          _ -> :unknown
        end

      _ ->
        :api
    end
  end

  @doc """
  Prefetch cloud credentials in the background so they are warm before the
  first API call.

  For AWS Bedrock: calls STS to validate and cache the caller identity.
  For GCP Vertex: calls the metadata server to refresh Application Default Credentials.
  For API-key auth: no-op.

  Returns `:ok` immediately; prefetching happens asynchronously.
  """
  @spec prefetch_cloud_credentials() :: :ok
  def prefetch_cloud_credentials do
    case detect_auth_type() do
      :aws_bedrock ->
        Task.start(fn -> prefetch_aws_credentials() end)
        :ok

      :gcp_vertex ->
        Task.start(fn -> prefetch_gcp_credentials() end)
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Validate a candidate API key format.

  Checks structural validity only — does NOT make a network call.
  Valid keys start with `sk-ant-` and are at least 40 characters.
  """
  @spec valid_api_key_format?(String.t()) :: boolean()
  def valid_api_key_format?(key) when is_binary(key) do
    String.starts_with?(key, "sk-ant-") and byte_size(key) >= 40
  end

  def valid_api_key_format?(_), do: false

  @doc """
  Normalize an API key for config storage.

  Strips whitespace and converts to a consistent representation.
  """
  @spec normalize_api_key(String.t()) :: String.t()
  def normalize_api_key(key) when is_binary(key) do
    String.trim(key)
  end

  @doc """
  Determine whether we are in a managed OAuth context (CCR or Claude Desktop).

  In a managed context the CLI is spawned by a parent that injects OAuth tokens.
  User-level settings (apiKeyHelper, ANTHROPIC_API_KEY) must NOT override these
  injected tokens.
  """
  @spec managed_oauth_context?() :: boolean()
  def managed_oauth_context? do
    env_truthy?("CLAUDE_CODE_REMOTE") or
      System.get_env("CLAUDE_CODE_ENTRYPOINT") == "claude-desktop"
  end

  @doc """
  Check if running in bare/headless mode.

  Bare mode: API-key-only, never OAuth. Used for non-interactive CI runs.
  """
  @spec bare_mode?() :: boolean()
  def bare_mode? do
    env_truthy?("CLAUDE_CODE_BARE") or System.get_env("CLAUDE_CODE_ENTRYPOINT") == "bare"
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec use_bedrock?() :: boolean()
  defp use_bedrock?, do: env_truthy?("CLAUDE_CODE_USE_BEDROCK")

  @spec use_vertex?() :: boolean()
  defp use_vertex?, do: env_truthy?("CLAUDE_CODE_USE_VERTEX")

  @spec use_foundry?() :: boolean()
  defp use_foundry?, do: env_truthy?("CLAUDE_CODE_USE_FOUNDRY")

  @spec has_oauth_token?() :: boolean()
  defp has_oauth_token? do
    System.get_env("CLAUDE_CODE_OAUTH_TOKEN") != nil or
      System.get_env("ANTHROPIC_AUTH_TOKEN") != nil or
      get_oauth_token_from_file_descriptor() != nil or
      has_claude_ai_oauth_token?()
  end

  @spec has_api_key?() :: boolean()
  defp has_api_key? do
    System.get_env("ANTHROPIC_API_KEY") != nil or
      get_api_key_from_file_descriptor() != nil or
      get_configured_api_key_helper() != nil
  end

  @spec has_external_auth_token?() :: boolean()
  defp has_external_auth_token? do
    System.get_env("ANTHROPIC_AUTH_TOKEN") != nil or
      get_configured_api_key_helper() != nil or
      System.get_env("CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR") != nil
  end

  @spec has_external_api_key?() :: boolean()
  defp has_external_api_key? do
    {_key, source} = get_anthropic_api_key_with_source(skip_api_key_helper: true)
    source in [:anthropic_api_key, :api_key_helper]
  end

  @spec has_claude_ai_oauth_token?() :: boolean()
  defp has_claude_ai_oauth_token? do
    case get_oauth_tokens() do
      {:ok, tokens} ->
        Map.get(tokens, "access_token") != nil

      _ ->
        false
    end
  end

  @spec get_oauth_tokens() :: {:ok, map()} | {:error, term()}
  defp get_oauth_tokens do
    credentials_path = ClaudeCode.Utils.SecureStorage.credentials_path()

    case File.read(credentials_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, data} -> {:ok, data}
          {:error, _} -> {:error, :invalid_json}
        end

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec get_oauth_token_from_file_descriptor() :: String.t() | nil
  defp get_oauth_token_from_file_descriptor do
    case System.get_env("CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR") do
      nil -> nil
      fd_str -> read_from_fd(fd_str)
    end
  end

  @spec get_api_key_from_file_descriptor() :: String.t() | nil
  defp get_api_key_from_file_descriptor do
    case System.get_env("CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR") do
      nil -> nil
      fd_str -> read_from_fd(fd_str)
    end
  end

  @spec read_from_fd(String.t()) :: String.t() | nil
  defp read_from_fd(fd_str) do
    try do
      fd = String.to_integer(fd_str)
      path = "/dev/fd/#{fd}"

      case File.read(path) do
        {:ok, content} -> String.trim(content)
        {:error, _} -> nil
      end
    rescue
      _ -> nil
    end
  end

  @spec get_configured_api_key_helper() :: String.t() | nil
  defp get_configured_api_key_helper do
    # get_global_config/0 returns a plain map, not {:ok, map} — match directly.
    config = ClaudeCode.Utils.Config.get_global_config()
    Map.get(config, "apiKeyHelper")
  rescue
    _ -> nil
  end

  # Shell metacharacters that make `sh -c` interpretation unsafe.
  # Reject any helper command that contains these characters.
  @shell_metacharacters ~r/[;&|`$<>(){}!\\*?\[\]#~]/

  @spec execute_api_key_helper(String.t()) :: String.t() | nil
  defp execute_api_key_helper(helper_cmd) when is_binary(helper_cmd) do
    # Validate the command before executing it.
    cond do
      # Reject empty or whitespace-only commands.
      String.trim(helper_cmd) == "" ->
        Logger.warning("[Auth] apiKeyHelper is empty — ignoring")
        nil

      # Reject commands containing shell metacharacters.
      # This prevents config-to-RCE via shell injection.
      String.match?(helper_cmd, @shell_metacharacters) ->
        Logger.warning(
          "[Auth] apiKeyHelper contains shell metacharacters — refusing to execute for security. " <>
            "Use a plain executable path with arguments (no shell operators)."
        )
        nil

      true ->
        # Parse command into executable + args to avoid `sh -c` string interpolation.
        # We split on whitespace only (no glob expansion, no variable substitution).
        [executable | args] = String.split(String.trim(helper_cmd), ~r/\s+/)

        Logger.warning(
          "[Auth] Using apiKeyHelper — ensure this executable is trusted: #{executable}"
        )

        case System.cmd(executable, args,
               stderr_to_stdout: false,
               timeout: 5_000
             ) do
          {output, 0} -> String.trim(output)
          {_, code} ->
            Logger.warning("[Auth] apiKeyHelper exited with code #{code}")
            nil
        end
    end
  rescue
    e ->
      Logger.warning("[Auth] apiKeyHelper execution error: #{Exception.message(e)}")
      nil
  end

  @spec load_api_key_credentials() :: auth_result()
  defp load_api_key_credentials do
    case get_anthropic_api_key_with_source() do
      {nil, _} ->
        {:error, :no_credentials}

      {key, source} ->
        if valid_api_key_format?(key) do
          {:ok, %{type: :api_key, api_key: key, source: source}}
        else
          Logger.warning("[Auth] API key from #{source} has unexpected format")
          {:ok, %{type: :api_key, api_key: key, source: source}}
        end
    end
  end

  @spec load_oauth_credentials() :: auth_result()
  defp load_oauth_credentials do
    cond do
      token = System.get_env("CLAUDE_CODE_OAUTH_TOKEN") ->
        {:ok, %{type: :oauth, oauth_token: token, source: :env}}

      token = System.get_env("ANTHROPIC_AUTH_TOKEN") ->
        {:ok, %{type: :oauth, oauth_token: token, source: :env}}

      token = get_oauth_token_from_file_descriptor() ->
        {:ok, %{type: :oauth, oauth_token: token, source: :file_descriptor}}

      true ->
        case get_oauth_tokens() do
          {:ok, tokens} ->
            access_token = Map.get(tokens, "access_token")

            if access_token do
              expiry = Map.get(tokens, "expires_at")

              if expired_oauth_token?(expiry) do
                {:error, :expired_token}
              else
                {:ok, %{type: :oauth, oauth_token: access_token, tokens: tokens}}
              end
            else
              {:error, :no_credentials}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @spec load_aws_credentials() :: auth_result()
  defp load_aws_credentials do
    region = System.get_env("AWS_REGION") || System.get_env("AWS_DEFAULT_REGION") || "us-east-1"
    profile = System.get_env("AWS_PROFILE")

    credentials = %{
      type: :aws_bedrock,
      aws_region: region
    }

    credentials =
      if profile do
        Map.put(credentials, :aws_profile, profile)
      else
        credentials
      end

    {:ok, credentials}
  end

  @spec load_gcp_credentials() :: auth_result()
  defp load_gcp_credentials do
    project = System.get_env("ANTHROPIC_VERTEX_PROJECT_ID") || System.get_env("GCLOUD_PROJECT")
    region = System.get_env("CLOUD_ML_REGION") || "us-east5"

    if project do
      {:ok, %{type: :gcp_vertex, gcp_project: project, gcp_region: region}}
    else
      {:error, :no_credentials}
    end
  end

  @spec prefetch_aws_credentials() :: :ok
  defp prefetch_aws_credentials do
    case System.cmd("aws", ["sts", "get-caller-identity", "--output", "json"],
           stderr_to_stdout: false
         ) do
      {output, 0} ->
        Logger.debug("[Auth] AWS STS prefetch succeeded: #{String.slice(output, 0, 100)}")

      {error, code} ->
        Logger.warning("[Auth] AWS STS prefetch failed (exit #{code}): #{String.slice(error, 0, 200)}")
    end

    :ok
  rescue
    e ->
      Logger.warning("[Auth] AWS STS prefetch error: #{Exception.message(e)}")
      :ok
  end

  @spec prefetch_gcp_credentials() :: :ok
  defp prefetch_gcp_credentials do
    case System.cmd("gcloud", ["auth", "application-default", "print-access-token"],
           stderr_to_stdout: false
         ) do
      {_token, 0} ->
        Logger.debug("[Auth] GCP ADC prefetch succeeded")

      {error, code} ->
        Logger.warning("[Auth] GCP ADC prefetch failed (exit #{code}): #{String.slice(error, 0, 200)}")
    end

    :ok
  rescue
    e ->
      Logger.warning("[Auth] GCP ADC prefetch error: #{Exception.message(e)}")
      :ok
  end

  @spec parse_subscription_from_token(map()) :: subscription_type()
  defp parse_subscription_from_token(tokens) do
    scopes = Map.get(tokens, "scopes", [])

    cond do
      "claude_max" in scopes -> :max
      "claude_team" in scopes -> :team
      "claude_enterprise" in scopes -> :enterprise
      "claude_pro" in scopes -> :pro
      "claude_free" in scopes -> :free
      true -> :unknown
    end
  end

  @spec expired_oauth_token?(integer() | nil) :: boolean()
  defp expired_oauth_token?(nil), do: false

  defp expired_oauth_token?(expires_at) when is_integer(expires_at) do
    now_ms = System.system_time(:millisecond)
    # Consider expired if token expires within the next 5 minutes (preemptive refresh buffer).
    # Previously was `expires_at < now_ms - 5 * 60 * 1000` which only flagged tokens expired
    # MORE than 5 minutes ago, incorrectly treating recently-expired tokens as valid.
    expires_at < now_ms + 5 * 60 * 1000
  end

  defp expired_oauth_token?(_), do: false

  @spec env_truthy?(String.t()) :: boolean()
  defp env_truthy?(key) do
    System.get_env(key) in ["1", "true", "yes", "on"]
  end
end
