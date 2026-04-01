defmodule ClaudeCode.Services.API.Router do
  @moduledoc """
  Provider router — selects and delegates to the correct API provider.

  The router is the single entry point that the rest of the codebase calls.
  It determines which provider to use (Anthropic, OpenAI, Bedrock, Vertex,
  OpenRouter, or Ollama), constructs the appropriate provider module, and
  delegates the request.  Callers never need to reference a provider module
  directly.

  ## Provider selection order

  1. Explicit `:provider` opt — `:anthropic | :openai | :bedrock | :vertex |
     :openrouter | :ollama` (or a module atom for custom providers)
  2. `CLAUDE_CODE_API_PROVIDER` environment variable — same atom strings
  3. `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_API_KEY` env → Anthropic
  4. `OPENAI_API_KEY` env → OpenAI
  5. `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY` env → Bedrock
  6. `GOOGLE_APPLICATION_CREDENTIALS` / `ANTHROPIC_VERTEX_PROJECT_ID` env → Vertex
  7. `OPENROUTER_API_KEY` env → OpenRouter
  8. `OLLAMA_HOST` env → Ollama
  9. Default fallback → Anthropic

  ## Usage

      # Automatic provider selection
      Router.create_message(messages, tools, model: "claude-sonnet-4-5")

      # Explicit provider
      Router.stream_message(messages, tools,
        provider: :openai,
        model: "gpt-4o",
        callback: callback_fn
      )

      # Verify which provider is active
      :anthropic = Router.active_provider(opts)

  ## Transparent switching

  All provider-specific opts are forwarded to the provider unchanged.
  The router strips the `:provider` key before forwarding so providers
  never see it.

  ## Thinking / tools capability gating

  When the selected provider does not support thinking blocks or tools,
  those fields are silently stripped from the request before forwarding.
  This lets callers construct a single request map and rely on the router
  to normalise it.
  """

  require Logger

  alias ClaudeCode.Services.API.Provider
  alias ClaudeCode.Services.API.Providers.Anthropic
  alias ClaudeCode.Services.API.Providers.Bedrock
  alias ClaudeCode.Services.API.Providers.Ollama
  alias ClaudeCode.Services.API.Providers.OpenAI
  alias ClaudeCode.Services.API.Providers.OpenRouter
  alias ClaudeCode.Services.API.Providers.Vertex

  @type provider_name :: :anthropic | :openai | :bedrock | :vertex | :openrouter | :ollama | module()

  # Explicit allowlist for converting user-supplied provider name strings to atoms.
  # This prevents atom table exhaustion from untrusted input.
  @provider_allowlist %{
    "anthropic" => :anthropic,
    "openai" => :openai,
    "bedrock" => :bedrock,
    "vertex" => :vertex,
    "openrouter" => :openrouter,
    "ollama" => :ollama
  }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Create a complete (non-streaming) message using the auto-selected or
  explicitly specified provider.

  All opts are forwarded to the underlying provider after stripping the
  `:provider` routing key.
  """
  @spec create_message(messages :: [map()], tools :: [map()], opts :: keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_message(messages, tools, opts \\ []) do
    provider = resolve_provider(opts)
    clean_opts = Keyword.delete(opts, :provider)

    Logger.debug("[Router] create_message via #{provider.name()}")

    {messages, tools, clean_opts} = apply_capability_guards(provider, messages, tools, clean_opts)
    provider.create_message(messages, tools, clean_opts)
  end

  @doc """
  Stream a message using the auto-selected or explicitly specified provider.

  The `:callback` opt is required and must be a 1-arity function with the
  same contract as `ClaudeCode.Services.API.Client.stream_message/3`.
  """
  @spec stream_message(messages :: [map()], tools :: [map()], opts :: keyword()) ::
          {:ok, map()} | {:error, term()}
  def stream_message(messages, tools, opts \\ []) do
    provider = resolve_provider(opts)
    clean_opts = Keyword.delete(opts, :provider)

    Logger.debug("[Router] stream_message via #{provider.name()}")

    {messages, tools, clean_opts} = apply_capability_guards(provider, messages, tools, clean_opts)
    provider.stream_message(messages, tools, clean_opts)
  end

  @doc """
  Returns the provider module that would be selected for the given opts,
  without actually making any API calls. Useful for logging and diagnostics.
  """
  @spec active_provider(opts :: keyword()) :: module()
  def active_provider(opts \\ []) do
    resolve_provider(opts)
  end

  @doc """
  Returns the atom name of the active provider (e.g. `:anthropic`).
  """
  @spec active_provider_name(opts :: keyword()) :: String.t()
  def active_provider_name(opts \\ []) do
    resolve_provider(opts).name()
  end

  @doc """
  Returns true if the active provider supports extended thinking blocks.
  """
  @spec supports_thinking?(opts :: keyword()) :: boolean()
  def supports_thinking?(opts \\ []) do
    resolve_provider(opts).supports_thinking?()
  end

  @doc """
  Returns true if the active provider supports tool use.
  """
  @spec supports_tools?(opts :: keyword()) :: boolean()
  def supports_tools?(opts \\ []) do
    resolve_provider(opts).supports_tools?()
  end

  @doc """
  Returns the maximum output token count for the given model under the
  active provider.
  """
  @spec max_tokens(model :: String.t(), opts :: keyword()) :: pos_integer()
  def max_tokens(model, opts \\ []) do
    resolve_provider(opts).max_tokens(model)
  end

  # ── Provider resolution ────────────────────────────────────────────────

  @spec resolve_provider(keyword()) :: module()
  defp resolve_provider(opts) do
    explicit = Keyword.get(opts, :provider)

    cond do
      explicit != nil ->
        provider_from_spec(explicit)

      env = System.get_env("CLAUDE_CODE_API_PROVIDER") ->
        provider_from_spec(env)

      true ->
        detect_from_env()
    end
  end

  defp provider_from_spec(name) when is_atom(name) do
    case name do
      :anthropic -> Anthropic
      :openai -> OpenAI
      :bedrock -> Bedrock
      :vertex -> Vertex
      :openrouter -> OpenRouter
      :ollama -> Ollama
      mod when is_atom(mod) ->
        # Allow passing a custom provider module directly
        if provider_module?(mod) do
          mod
        else
          Logger.warning("[Router] Unknown provider #{inspect(mod)}, falling back to Anthropic")
          Anthropic
        end
    end
  end

  defp provider_from_spec(name) when is_binary(name) do
    @provider_allowlist
    |> Map.get(String.downcase(name))
    |> case do
      nil ->
        Logger.warning("[Router] Unknown provider #{inspect(name)}, falling back to Anthropic")
        Anthropic

      atom ->
        provider_from_spec(atom)
    end
  end

  defp provider_from_spec(_), do: Anthropic

  defp detect_from_env do
    cond do
      System.get_env("ANTHROPIC_AUTH_TOKEN") || System.get_env("ANTHROPIC_API_KEY") ->
        Anthropic

      System.get_env("OPENAI_API_KEY") ->
        OpenAI

      System.get_env("AWS_ACCESS_KEY_ID") && System.get_env("AWS_SECRET_ACCESS_KEY") ->
        Bedrock

      System.get_env("GOOGLE_APPLICATION_CREDENTIALS") ||
          System.get_env("ANTHROPIC_VERTEX_PROJECT_ID") ->
        Vertex

      System.get_env("OPENROUTER_API_KEY") ->
        OpenRouter

      System.get_env("OLLAMA_HOST") ->
        Ollama

      true ->
        Anthropic
    end
  end

  # ── Capability guards ─────────────────────────────────────────────────

  # Strip unsupported fields from the request so providers never see opts
  # they cannot handle.
  defp apply_capability_guards(provider, messages, tools, opts) do
    opts =
      if provider.supports_thinking?() do
        opts
      else
        Keyword.delete(opts, :thinking)
      end

    tools =
      if provider.supports_tools?() do
        tools
      else
        []
      end

    opts =
      if provider.supports_tools?() do
        opts
      else
        opts
        |> Keyword.delete(:tool_choice)
      end

    {messages, tools, opts}
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  # Cheap check whether a module atom implements the Provider behaviour.
  defp provider_module?(mod) do
    try do
      Code.ensure_loaded?(mod) and
        function_exported?(mod, :stream_message, 3) and
        function_exported?(mod, :create_message, 3) and
        function_exported?(mod, :name, 0)
    rescue
      _ -> false
    end
  end
end
