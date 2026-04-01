defmodule ClaudeCode.Constants.SystemPrompt do
  @moduledoc """
  System prompt section infrastructure and key constants.

  Ported from src/constants/systemPromptSections.ts and src/constants/system.ts.

  ## Section caching

  Each section carries a `cache_break` flag.  Sections with
  `cache_break: false` (the default) are computed once per session and
  cached until a `/clear` or `/compact` event clears the cache.  Sections
  with `cache_break: true` recompute every turn and will bust the prompt
  cache whenever their value changes.
  """

  # ---------------------------------------------------------------------------
  # System prompt prefix constants
  # ---------------------------------------------------------------------------

  @default_prefix "You are Claude Code, Anthropic's official CLI for Claude."
  @agent_sdk_preset_prefix "You are Claude Code, Anthropic's official CLI for Claude, running within the Claude Agent SDK."
  @agent_sdk_prefix "You are a Claude agent, built on Anthropic's Claude Agent SDK."

  @doc "Default Claude Code system prompt prefix."
  def default_prefix, do: @default_prefix

  @doc """
  Prefix used when running inside the Claude Agent SDK with a preset
  Claude Code system prompt.
  """
  def agent_sdk_preset_prefix, do: @agent_sdk_preset_prefix

  @doc "Generic Claude Agent SDK prefix (no Claude Code branding)."
  def agent_sdk_prefix, do: @agent_sdk_prefix

  @doc "All valid CLI system prompt prefix values as a MapSet."
  def cli_sysprompt_prefixes do
    MapSet.new([@default_prefix, @agent_sdk_preset_prefix, @agent_sdk_prefix])
  end

  @doc """
  Returns the appropriate CLI system prompt prefix.

  - Vertex AI always uses the default prefix.
  - Non-interactive sessions without an appended system prompt use the
    generic Agent SDK prefix.
  - Non-interactive sessions with an appended system prompt use the
    Claude Code preset Agent SDK prefix.
  - All other cases use the default prefix.
  """
  @spec cli_sysprompt_prefix(keyword()) :: String.t()
  def cli_sysprompt_prefix(opts \\ []) do
    provider = Keyword.get(opts, :api_provider, :anthropic)
    non_interactive = Keyword.get(opts, :is_non_interactive, false)
    has_append = Keyword.get(opts, :has_append_system_prompt, false)

    cond do
      provider == :vertex -> @default_prefix
      non_interactive and has_append -> @agent_sdk_preset_prefix
      non_interactive -> @agent_sdk_prefix
      true -> @default_prefix
    end
  end

  # ---------------------------------------------------------------------------
  # Dynamic boundary marker
  # ---------------------------------------------------------------------------

  @doc """
  Boundary marker separating static (cross-org cacheable) content from
  dynamic content.

  Everything **before** this marker in the system prompt array can use
  `scope: :global`.  Everything **after** contains user/session-specific
  content and must not be globally cached.

  WARNING: Do not remove or reorder this marker without updating the cache
  logic in the API utilities.
  """
  def system_prompt_dynamic_boundary, do: "__SYSTEM_PROMPT_DYNAMIC_BOUNDARY__"

  # ---------------------------------------------------------------------------
  # Claude Code docs map URL
  # ---------------------------------------------------------------------------

  @doc "URL for the Claude Code documentation map."
  def claude_code_docs_map_url, do: "https://code.claude.com/docs/en/claude_code_docs_map.md"

  # ---------------------------------------------------------------------------
  # Section struct and helpers
  # ---------------------------------------------------------------------------

  @typedoc """
  A system prompt section.

  - `:name` — unique identifier for the section (used as cache key).
  - `:compute` — zero-arity function returning `{:ok, String.t()} |
    {:ok, nil} | {:error, term()}`.
  - `:cache_break` — when `true` the section recomputes every turn and
    may invalidate the prompt cache.
  """
  @type section :: %{
          name: String.t(),
          compute: (-> {:ok, String.t() | nil} | {:error, term()}),
          cache_break: boolean()
        }

  @doc """
  Creates a memoised system prompt section.

  Computed once per session, cached until `/clear` or `/compact`.
  """
  @spec section(String.t(), (-> {:ok, String.t() | nil} | {:error, term()})) :: section()
  def section(name, compute) when is_binary(name) and is_function(compute, 0) do
    %{name: name, compute: compute, cache_break: false}
  end

  @doc """
  Creates a volatile system prompt section that recomputes every turn.

  This **will** break the prompt cache when the returned value changes.
  The `reason` argument is documentation-only and explains why
  cache-breaking is necessary.
  """
  @spec dangerous_uncached_section(String.t(), (-> {:ok, String.t() | nil} | {:error, term()}), String.t()) ::
          section()
  def dangerous_uncached_section(name, compute, _reason)
      when is_binary(name) and is_function(compute, 0) do
    %{name: name, compute: compute, cache_break: true}
  end

  @doc """
  Resolves all system prompt sections, returning a list of strings (or
  `nil` for sections that returned no content).

  Uses the provided cache map for non-cache-breaking sections. Returns the
  resolved values together with an updated cache.
  """
  @spec resolve_sections([section()], map()) :: {[String.t() | nil], map()}
  def resolve_sections(sections, cache \\ %{}) when is_list(sections) do
    {values, updated_cache} =
      Enum.reduce(sections, {[], cache}, fn section, {acc, cache_acc} ->
        {value, new_cache} =
          if not section.cache_break and Map.has_key?(cache_acc, section.name) do
            {Map.get(cache_acc, section.name), cache_acc}
          else
            case section.compute.() do
              {:ok, v} ->
                {v, Map.put(cache_acc, section.name, v)}

              {:error, _} ->
                {nil, cache_acc}
            end
          end

        {acc ++ [value], new_cache}
      end)

    {values, updated_cache}
  end
end
