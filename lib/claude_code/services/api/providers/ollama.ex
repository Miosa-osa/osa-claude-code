defmodule ClaudeCode.Services.API.Providers.Ollama do
  @moduledoc """
  Provider implementation for Ollama local inference.

  Ollama exposes an OpenAI-compatible API at `http://localhost:11434` by
  default. This provider routes requests to that endpoint, handling auth
  (none required), model selection, and the OpenAI-compatible translation
  layer.

  ## Configuration opts

    * `:base_url` — Ollama base URL (falls back to `OLLAMA_HOST`, then "http://localhost:11434")
    * `:model` — local model name (e.g. "llama3.1", "qwen2.5-coder", "mistral")
      Claude model names are mapped to common local equivalents
    * `:max_tokens` — maximum output tokens (default: 4096)
    * `:system` — system prompt string
    * `:tools` — tool definitions in Anthropic format (requires a tool-capable model)
    * `:tool_choice` — tool choice in Anthropic format
    * `:temperature` — sampling temperature
    * `:timeout_ms` — HTTP request timeout (default: 600_000 — local inference can be slow)
    * `:max_retries` — max retry attempts (default: 3 — Ollama rarely fails transiently)

  ## Model selection

  Claude model names are automatically mapped to popular local equivalents:

      claude-opus-*    →  llama3.3
      claude-sonnet-*  →  qwen2.5-coder:32b (coding-focused)
      claude-haiku-*   →  qwen2.5-coder:7b

  Pass a literal local model name to bypass mapping.

  ## Tool support

  Tool use works with Ollama models that support function calling
  (e.g. llama3.1, qwen2.5, mistral-nemo). The provider translates Anthropic
  tool definitions to OpenAI function format. Models without native tool
  support will return text responses.

  ## Thinking / reasoning

  Ollama does not natively support Anthropic-style thinking blocks. Thinking
  configuration is silently ignored. Some models (e.g. `deepseek-r1`) produce
  `<think>` tags in their output which are preserved as plain text.
  """

  use ClaudeCode.Services.API.Provider

  require Logger

  # Ollama uses the same OpenAI-compatible format; reuse the translator.
  alias ClaudeCode.Services.API.Providers.OpenAI, as: OpenAIProvider

  @default_host "http://localhost:11434"
  @default_model "llama3.1"
  @default_max_retries 3

  # ── Provider callbacks ─────────────────────────────────────────────────

  @impl ClaudeCode.Services.API.Provider
  def name, do: "ollama"

  @impl ClaudeCode.Services.API.Provider
  def supports_thinking?, do: false

  @impl ClaudeCode.Services.API.Provider
  def supports_tools?, do: true

  @impl ClaudeCode.Services.API.Provider
  def max_tokens(_model), do: 4_096

  @impl ClaudeCode.Services.API.Provider
  def create_message(messages, tools, opts) do
    OpenAIProvider.create_message(messages, tools, patch_opts(opts))
  end

  @impl ClaudeCode.Services.API.Provider
  def stream_message(messages, tools, opts) do
    OpenAIProvider.stream_message(messages, tools, patch_opts(opts))
  end

  # ── Private helpers ────────────────────────────────────────────────────

  defp patch_opts(opts) do
    base_url = ollama_base_url(opts)
    model = resolve_model(Keyword.get(opts, :model, @default_model))

    opts
    # No API key for Ollama; pass empty string so the OpenAI provider
    # sends "Bearer " which Ollama ignores.
    |> Keyword.put_new(:api_key, "")
    |> Keyword.put(:base_url, base_url)
    |> Keyword.put(:model, model)
    |> Keyword.put_new(:max_retries, @default_max_retries)
    # Strip thinking — Ollama does not support it
    |> Keyword.delete(:thinking)
  end

  defp ollama_base_url(opts) do
    host =
      Keyword.get(opts, :base_url) ||
        System.get_env("OLLAMA_HOST") ||
        @default_host

    # Strip any trailing slash; the OpenAI provider appends /v1/chat/completions
    # which results in http://localhost:11434/v1/chat/completions — exactly what
    # Ollama's OpenAI-compat endpoint expects.
    String.trim_trailing(host, "/")
  end

  # Map Claude model names to popular Ollama model equivalents.
  @claude_to_ollama %{
    "claude-opus-4-5" => "llama3.3",
    "claude-sonnet-4-5" => "qwen2.5-coder:32b",
    "claude-haiku-4-5" => "qwen2.5-coder:7b",
    "claude-3-7-sonnet-20250219" => "qwen2.5-coder:32b",
    "claude-3-5-sonnet-20241022" => "qwen2.5-coder:14b",
    "claude-3-5-haiku-20241022" => "qwen2.5-coder:7b",
    "claude-3-opus-20240229" => "llama3.3"
  }

  defp resolve_model(model) do
    cond do
      # Already a local model name (no dots, no dashes after the first word, etc.)
      # Heuristic: local names don't look like Anthropic version strings
      mapped = Map.get(@claude_to_ollama, model) -> mapped
      # Models that start with "claude-" but weren't in the map above
      String.starts_with?(model, "claude-") ->
        cond do
          String.contains?(model, "opus") -> "llama3.3"
          String.contains?(model, "sonnet") -> "qwen2.5-coder:14b"
          String.contains?(model, "haiku") -> "qwen2.5-coder:7b"
          true -> @default_model
        end
      # Treat as a direct Ollama model name
      true -> model
    end
  end
end
