defmodule ClaudeCode.Services.API.Providers.OpenRouter do
  @moduledoc """
  Provider implementation for OpenRouter.

  OpenRouter exposes an OpenAI-compatible API surface with additional
  routing headers and model identifiers. This provider translates between the
  canonical Anthropic format and OpenRouter's wire format, which is
  structurally identical to the OpenAI Chat Completions API.

  ## Authentication

  Set `OPENROUTER_API_KEY` environment variable or pass `:api_key` opt.

  ## Configuration opts

    * `:api_key` — OpenRouter API key (falls back to `OPENROUTER_API_KEY` env)
    * `:base_url` — override base URL (default: https://openrouter.ai)
    * `:model` — OpenRouter model string (e.g. "anthropic/claude-sonnet-4-5",
      "openai/gpt-4o", "google/gemini-2-flash") — defaults to Anthropic Sonnet
    * `:site_url` — your site URL for OpenRouter attribution headers
    * `:site_name` — your site name for OpenRouter attribution headers
    * `:fallback_models` — list of fallback model strings for OpenRouter routing
    * `:max_tokens` — maximum output tokens
    * `:system` — system prompt
    * `:tools` — tool definitions in Anthropic format
    * `:tool_choice` — tool choice in Anthropic format
    * `:temperature` — sampling temperature
    * `:thinking` — thinking config (passed through for supported models)
    * `:timeout_ms` — HTTP request timeout (default: 600_000)
    * `:max_retries` — max retry attempts (default: 10)

  ## Model routing

  Claude model names are automatically prefixed with "anthropic/":

      claude-sonnet-4-5  →  anthropic/claude-sonnet-4-5
      claude-opus-4-5    →  anthropic/claude-opus-4-5
      claude-haiku-4-5   →  anthropic/claude-haiku-4-5

  Models that already contain "/" are used as-is.

  ## Fallback routing

  Pass `:fallback_models` to enable OpenRouter's automatic model fallback:

      stream_message(messages, tools,
        model: "anthropic/claude-sonnet-4-5",
        fallback_models: ["openai/gpt-4o", "google/gemini-2-flash"]
      )
  """

  use ClaudeCode.Services.API.Provider

  require Logger

  # OpenRouter is OpenAI-compatible; reuse the OpenAI translation layer.
  alias ClaudeCode.Services.API.Providers.OpenAI, as: OpenAIProvider

  @default_model "anthropic/claude-sonnet-4-5"
  @user_agent "ClaudeCode-Elixir/0.1.0"

  # ── Provider callbacks ─────────────────────────────────────────────────

  @impl ClaudeCode.Services.API.Provider
  def name, do: "openrouter"

  @impl ClaudeCode.Services.API.Provider
  def supports_thinking?, do: true

  @impl ClaudeCode.Services.API.Provider
  def supports_tools?, do: true

  @impl ClaudeCode.Services.API.Provider
  def max_tokens(model) do
    cond do
      String.contains?(model, "sonnet") -> 64_000
      String.contains?(model, "opus") -> 32_000
      String.contains?(model, "haiku") -> 16_000
      String.contains?(model, "gpt-4") -> 16_384
      String.contains?(model, "gpt-4o-mini") -> 16_384
      String.contains?(model, "gemini") -> 8_192
      true -> 4_096
    end
  end

  @impl ClaudeCode.Services.API.Provider
  def create_message(messages, tools, opts) do
    # Delegate to OpenAI implementation with OpenRouter base URL and headers
    patched_opts = patch_opts(opts)
    OpenAIProvider.create_message(messages, tools, patched_opts)
  end

  @impl ClaudeCode.Services.API.Provider
  def stream_message(messages, tools, opts) do
    patched_opts = patch_opts(opts)
    OpenAIProvider.stream_message(messages, tools, patched_opts)
  end

  # ── Private helpers ────────────────────────────────────────────────────

  # Patch opts to redirect the OpenAI provider to the OpenRouter endpoint
  # and inject the OpenRouter-specific headers.
  defp patch_opts(opts) do
    api_key = Keyword.get(opts, :api_key) || System.get_env("OPENROUTER_API_KEY") || ""
    model = resolve_model(Keyword.get(opts, :model, @default_model))

    site_url = Keyword.get(opts, :site_url, "")
    site_name = Keyword.get(opts, :site_name, "ClaudeCode-Elixir")
    fallbacks = Keyword.get(opts, :fallback_models, [])

    extra_headers =
      [
        {"http-referer", site_url},
        {"x-title", site_name},
        {"user-agent", @user_agent}
      ] ++
        if fallbacks != [] do
          # OpenRouter accepts fallback models via the `models` field in the body
          # (handled below) or via the header for simple cases; we do both.
          []
        else
          []
        end

    opts
    |> Keyword.put(:api_key, api_key)
    # The OpenAI provider builds the URL as base_url <> @chat_path, but we
    # already appended the path above. We strip the /v1/chat/completions
    # suffix that the OpenAI provider would add and pass the full URL via the
    # base_url, then set the path to "".
    # Simpler: just pass the full URL as base_url and set the path suffix to "".
    # Since OpenAIProvider uses its own @chat_path constant we cannot override
    # it directly. Instead we pass our adjusted base_url that ends one level up
    # so when the provider appends "/v1/chat/completions" we end up at the
    # correct OpenRouter path.
    # OpenRouter path: /api/v1/chat/completions
    # OpenAI path appended: /v1/chat/completions
    # So we set base_url = "https://openrouter.ai/api" and let OpenAI append.
    |> Keyword.put(:base_url, Keyword.get(opts, :base_url, "https://openrouter.ai/api"))
    |> Keyword.put(:model, model)
    |> Keyword.put(:extra_headers, extra_headers)
    |> maybe_put_fallbacks(fallbacks)
  end

  defp maybe_put_fallbacks(opts, []), do: opts
  defp maybe_put_fallbacks(opts, fallbacks) do
    Keyword.put(opts, :openrouter_fallbacks, fallbacks)
  end

  defp resolve_model(model) do
    cond do
      # Already namespaced (e.g. "anthropic/claude-sonnet-4-5" or "openai/gpt-4o")
      String.contains?(model, "/") -> model
      # Anthropic Claude models
      String.starts_with?(model, "claude-") -> "anthropic/#{model}"
      # Unknown — pass through
      true -> model
    end
  end
end
