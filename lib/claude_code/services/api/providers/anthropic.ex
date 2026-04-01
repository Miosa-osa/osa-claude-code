defmodule ClaudeCode.Services.API.Providers.Anthropic do
  @moduledoc """
  Provider implementation for the Anthropic Messages API.

  This is a thin wrapper around the existing client logic. All heavy lifting
  (HTTP, retry, SSE parsing) lives in `ClaudeCode.Services.API.Client`.  This
  module exists so that the Router can treat Anthropic as just another provider
  and the rest of the codebase can call through the unified interface.

  ## Authentication

  Checked in order:
  1. `:api_key` opt
  2. `:oauth_token` opt
  3. `ANTHROPIC_API_KEY` environment variable
  4. `ANTHROPIC_AUTH_TOKEN` environment variable

  ## Configuration

  All opts are forwarded verbatim to `Client.create_message/2` and
  `Client.stream_message/3`. See that module for the full option reference.
  """

  use ClaudeCode.Services.API.Provider

  alias ClaudeCode.Services.API.Client
  alias ClaudeCode.Services.API.Models

  @impl ClaudeCode.Services.API.Provider
  def name, do: "anthropic"

  @impl ClaudeCode.Services.API.Provider
  def supports_thinking?, do: true

  @impl ClaudeCode.Services.API.Provider
  def supports_tools?, do: true

  @impl ClaudeCode.Services.API.Provider
  def max_tokens(model), do: Models.max_output_tokens(model)

  @impl ClaudeCode.Services.API.Provider
  def create_message(messages, tools, opts) do
    request = build_request(messages, tools, opts)
    Client.create_message(request, opts)
  end

  @impl ClaudeCode.Services.API.Provider
  def stream_message(messages, tools, opts) do
    callback = Keyword.fetch!(opts, :callback)
    clean_opts = Keyword.delete(opts, :callback)
    request = build_request(messages, tools, clean_opts)
    Client.stream_message(request, callback, clean_opts)
  end

  # ── Private helpers ────────────────────────────────────────────────────

  defp build_request(messages, tools, opts) do
    model = Keyword.get(opts, :model, Models.default_sonnet())

    base = %{
      messages: messages,
      model: model,
      max_tokens: Keyword.get(opts, :max_tokens, Models.max_output_tokens(model))
    }

    base
    |> maybe_put_opt(:system, opts)
    |> maybe_put_opt(:tool_choice, opts)
    |> maybe_put_opt(:thinking, opts)
    |> maybe_put_opt(:betas, opts)
    |> maybe_put_opt(:metadata, opts)
    |> maybe_put_opt(:temperature, opts)
    |> put_tools(tools)
  end

  defp maybe_put_opt(map, key, opts) do
    case Keyword.get(opts, key) do
      nil -> map
      val -> Map.put(map, key, val)
    end
  end

  defp put_tools(map, []), do: map
  defp put_tools(map, tools), do: Map.put(map, :tools, tools)
end
