defmodule ClaudeCode.Constants.System do
  @moduledoc """
  Critical system constants — system-prompt prefixes and attribution header.

  Ported from: src/constants/system.ts
  """

  @default_prefix "You are Claude Code, Anthropic's official CLI for Claude."
  @agent_sdk_claude_code_preset_prefix "You are Claude Code, Anthropic's official CLI for Claude, running within the Claude Agent SDK."
  @agent_sdk_prefix "You are a Claude agent, built on Anthropic's Claude Agent SDK."

  @cli_sysprompt_prefixes MapSet.new([
    @default_prefix,
    @agent_sdk_claude_code_preset_prefix,
    @agent_sdk_prefix
  ])

  @doc """
  The set of all known CLI system-prompt prefix strings.

  Used by `split_sys_prompt_prefix/1` to identify prefix blocks by content
  rather than position.
  """
  @spec cli_sysprompt_prefixes() :: MapSet.t(String.t())
  def cli_sysprompt_prefixes, do: @cli_sysprompt_prefixes

  @doc """
  Returns the appropriate CLI system-prompt prefix for the current context.

  Options:
    - `:is_non_interactive` — `true` when running headless / SDK mode
    - `:has_append_system_prompt` — `true` when `--append-system-prompt` was given
    - `:api_provider` — `:vertex | :anthropic | other` (defaults to `:anthropic`)
  """
  @spec get_cli_sysprompt_prefix(keyword()) :: String.t()
  def get_cli_sysprompt_prefix(opts \\ []) do
    api_provider = Keyword.get(opts, :api_provider, :anthropic)
    is_non_interactive = Keyword.get(opts, :is_non_interactive, false)
    has_append_system_prompt = Keyword.get(opts, :has_append_system_prompt, false)

    cond do
      api_provider == :vertex ->
        @default_prefix

      is_non_interactive and has_append_system_prompt ->
        @agent_sdk_claude_code_preset_prefix

      is_non_interactive ->
        @agent_sdk_prefix

      true ->
        @default_prefix
    end
  end

  @doc """
  Returns the `x-anthropic-billing-header` value for API requests.

  Returns an empty string when the attribution header is disabled via the
  `CLAUDE_CODE_ATTRIBUTION_HEADER` environment variable.

  Options:
    - `fingerprint` — fingerprint string included in `cc_version`
    - `version` — application version string (defaults to `"unknown"`)
    - `workload` — optional workload hint (e.g. `"cron"`)
  """
  @spec get_attribution_header(String.t(), keyword()) :: String.t()
  def get_attribution_header(fingerprint, opts \\ []) do
    if attribution_header_enabled?() do
      version = Keyword.get(opts, :version, "unknown")
      workload = Keyword.get(opts, :workload, nil)
      entrypoint = System.get_env("CLAUDE_CODE_ENTRYPOINT") || "unknown"

      full_version = "#{version}.#{fingerprint}"
      workload_pair = if workload, do: " cc_workload=#{workload};", else: ""

      "x-anthropic-billing-header: cc_version=#{full_version}; cc_entrypoint=#{entrypoint};#{workload_pair}"
    else
      ""
    end
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp attribution_header_enabled? do
    case System.get_env("CLAUDE_CODE_ATTRIBUTION_HEADER") do
      v when v in [nil, "", "1", "true", "yes"] -> v != "0" and v != "false" and v != "no"
      "0" -> false
      "false" -> false
      "no" -> false
      _ -> true
    end
  end
end
