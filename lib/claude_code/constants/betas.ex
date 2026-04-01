defmodule ClaudeCode.Constants.Betas do
  @moduledoc """
  API beta feature flag header strings.

  Ported from src/constants/betas.ts.

  ## Provider-specific behaviour

  - **Bedrock** only supports a limited set of beta headers and only via
    `extraBodyParams`.  Headers in `bedrock_extra_params_headers/0` must be
    sent as body params, not as HTTP headers.

  - **Vertex** `countTokens` API accepts only the headers listed in
    `vertex_count_tokens_allowed_betas/0`; other betas produce 400 errors.

  ## Runtime-conditional headers

  A small number of headers in the TypeScript source are conditionally
  empty strings depending on feature flags (`bun:bundle` dead-code
  elimination) or environment variables (`USER_TYPE`).  At the Elixir layer
  these are exposed as zero-arity functions so callers can decide whether to
  include them; the module provides a `resolve/1` helper that filters out
  empty strings.
  """

  @claude_code_20250219 "claude-code-20250219"
  @interleaved_thinking "interleaved-thinking-2025-05-14"
  @context_1m "context-1m-2025-08-07"
  @context_management "context-management-2025-06-27"
  @structured_outputs "structured-outputs-2025-12-15"
  @web_search "web-search-2025-03-05"
  @tool_search_1p "advanced-tool-use-2025-11-20"
  @tool_search_3p "tool-search-tool-2025-10-19"
  @effort "effort-2025-11-24"
  @task_budgets "task-budgets-2026-03-13"
  @prompt_caching_scope "prompt-caching-scope-2026-01-05"
  @fast_mode "fast-mode-2026-02-01"
  @redact_thinking "redact-thinking-2026-02-12"
  @token_efficient_tools "token-efficient-tools-2026-03-28"
  @advisor "advisor-tool-2026-03-01"

  # -------------------------------------------------------------------------
  # All stable beta header values
  # -------------------------------------------------------------------------

  def claude_code_20250219_beta_header, do: @claude_code_20250219
  def interleaved_thinking_beta_header, do: @interleaved_thinking
  def context_1m_beta_header, do: @context_1m
  def context_management_beta_header, do: @context_management
  def structured_outputs_beta_header, do: @structured_outputs
  def web_search_beta_header, do: @web_search

  @doc """
  Tool-search beta header for first-party API / Foundry.

  (`advanced-tool-use-2025-11-20`)
  """
  def tool_search_beta_header_1p, do: @tool_search_1p

  @doc """
  Tool-search beta header for Vertex AI / Bedrock.

  (`tool-search-tool-2025-10-19`)
  """
  def tool_search_beta_header_3p, do: @tool_search_3p

  def effort_beta_header, do: @effort
  def task_budgets_beta_header, do: @task_budgets
  def prompt_caching_scope_beta_header, do: @prompt_caching_scope
  def fast_mode_beta_header, do: @fast_mode
  def redact_thinking_beta_header, do: @redact_thinking
  def token_efficient_tools_beta_header, do: @token_efficient_tools
  def advisor_beta_header, do: @advisor

  # -------------------------------------------------------------------------
  # Feature-gated headers
  # These return the header string when the feature is active and an empty
  # string otherwise, mirroring the TypeScript `feature('X') ? "..." : ""`
  # pattern.  Use `resolve/1` to strip empty strings before sending.
  # -------------------------------------------------------------------------

  @doc """
  AFK mode beta header.

  In the TypeScript source this is only set when the `TRANSCRIPT_CLASSIFIER`
  feature flag is active.  At the Elixir layer the caller decides whether to
  include this; the value is always returned here.

  (`afk-mode-2026-01-31`)
  """
  def afk_mode_beta_header, do: "afk-mode-2026-01-31"

  @doc """
  CLI internal beta header.

  In the TypeScript source this is only set for `USER_TYPE === 'ant'` builds.
  At the Elixir layer the caller decides whether to include this.

  (`cli-internal-2026-02-09`)
  """
  def cli_internal_beta_header, do: "cli-internal-2026-02-09"

  @doc """
  Connector text summarisation beta header.

  In the TypeScript source this is only set when the `CONNECTOR_TEXT`
  feature flag is active.

  (`summarize-connector-text-2026-03-13`)
  """
  def summarize_connector_text_beta_header, do: "summarize-connector-text-2026-03-13"

  # -------------------------------------------------------------------------
  # Bedrock — headers that must go in extraBodyParams
  # -------------------------------------------------------------------------

  @doc """
  Beta headers that Bedrock requires in `extraBodyParams` rather than HTTP
  headers.
  """
  def bedrock_extra_params_headers do
    MapSet.new([
      @interleaved_thinking,
      @context_1m,
      @tool_search_3p
    ])
  end

  # -------------------------------------------------------------------------
  # Vertex — headers allowed in countTokens API
  # -------------------------------------------------------------------------

  @doc """
  Beta headers allowed on the Vertex `countTokens` API.

  Other betas will cause 400 errors on that endpoint.
  """
  def vertex_count_tokens_allowed_betas do
    MapSet.new([
      @claude_code_20250219,
      @interleaved_thinking,
      @context_management
    ])
  end

  # -------------------------------------------------------------------------
  # Utility
  # -------------------------------------------------------------------------

  @doc """
  Filters out empty strings from a list of beta header values.

  Useful when assembling the final list of beta headers to send, because
  some headers are conditionally empty at runtime.

      iex> ClaudeCode.Constants.Betas.resolve(["foo", "", "bar", ""])
      ["foo", "bar"]
  """
  @spec resolve([String.t()]) :: [String.t()]
  def resolve(headers) when is_list(headers) do
    Enum.reject(headers, &(&1 == ""))
  end
end
