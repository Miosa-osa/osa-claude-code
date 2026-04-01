defmodule ClaudeCode.Constants.Product do
  @moduledoc """
  Product URLs and remote session helpers.

  Ported from src/constants/product.ts.
  """

  @product_url "https://claude.com/claude-code"
  @claude_ai_base_url "https://claude.ai"
  @claude_ai_staging_base_url "https://claude-ai.staging.ant.dev"
  @claude_ai_local_base_url "http://localhost:4000"

  @doc "Public product URL for Claude Code."
  def product_url, do: @product_url

  @doc "Production Claude AI base URL."
  def claude_ai_base_url, do: @claude_ai_base_url

  @doc "Staging Claude AI base URL."
  def claude_ai_staging_base_url, do: @claude_ai_staging_base_url

  @doc "Local-dev Claude AI base URL."
  def claude_ai_local_base_url, do: @claude_ai_local_base_url

  @doc """
  Returns `true` when the remote session targets the staging environment.

  Checks whether `session_id` contains `"_staging_"` or `ingress_url`
  contains `"staging"`.
  """
  @spec remote_session_staging?(String.t() | nil, String.t() | nil) :: boolean()
  def remote_session_staging?(session_id \\ nil, ingress_url \\ nil) do
    (is_binary(session_id) and String.contains?(session_id, "_staging_")) or
      (is_binary(ingress_url) and String.contains?(ingress_url, "staging"))
  end

  @doc """
  Returns `true` when the remote session targets a local-dev environment.

  Checks whether `session_id` contains `"_local_"` or `ingress_url`
  contains `"localhost"`.
  """
  @spec remote_session_local?(String.t() | nil, String.t() | nil) :: boolean()
  def remote_session_local?(session_id \\ nil, ingress_url \\ nil) do
    (is_binary(session_id) and String.contains?(session_id, "_local_")) or
      (is_binary(ingress_url) and String.contains?(ingress_url, "localhost"))
  end

  @doc """
  Returns the Claude AI base URL for the given session/ingress context.

  Resolves to the local, staging, or production URL based on the session ID
  and ingress URL.
  """
  @spec claude_ai_base_url(String.t() | nil, String.t() | nil) :: String.t()
  def claude_ai_base_url(session_id, ingress_url) do
    cond do
      remote_session_local?(session_id, ingress_url) -> @claude_ai_local_base_url
      remote_session_staging?(session_id, ingress_url) -> @claude_ai_staging_base_url
      true -> @claude_ai_base_url
    end
  end

  @doc """
  Returns the full session URL for a remote session.

  Applies the `cse_` -> `session_` compat shim before constructing the URL
  so that the claude.ai frontend can route the session correctly.

  See `toCompatSessionId` in the TypeScript source (bridge/sessionIdCompat.ts)
  for the canonical shim logic.
  """
  @spec remote_session_url(String.t(), String.t() | nil) :: String.t()
  def remote_session_url(session_id, ingress_url \\ nil) do
    compat_id = to_compat_session_id(session_id)
    base = claude_ai_base_url(compat_id, ingress_url)
    "#{base}/code/#{compat_id}"
  end

  # Mirrors toCompatSessionId: rewrite "cse_" prefix to "session_".
  # No-op for IDs already in session_* form.
  defp to_compat_session_id("cse_" <> rest), do: "session_" <> rest
  defp to_compat_session_id(id), do: id
end
