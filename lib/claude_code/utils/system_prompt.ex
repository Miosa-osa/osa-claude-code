defmodule ClaudeCode.Utils.SystemPrompt do
  @moduledoc """
  System prompt assembly for the Claude Code main loop.

  Ported from: src/utils/systemPrompt.ts

  ## Overview

  `build_effective_system_prompt/1` assembles the final system prompt list
  that is sent to the Anthropic API, applying the following priority order:

    0. `:override_system_prompt` — when set, completely replaces all others.
    1. Coordinator mode prompt — when `CLAUDE_CODE_COORDINATOR_MODE` is set.
    2. Agent system prompt — from the main-thread agent definition.
       - In proactive mode: appended to default; otherwise replaces it.
    3. `:custom_system_prompt` — set via `--system-prompt` CLI flag.
    4. `:default_system_prompt` — the standard Claude Code prompt.

  `:append_system_prompt` (e.g. `--append-system-prompt`) is always appended
  at the end unless `:override_system_prompt` is set.

  The return value is a `SystemPrompt` (a validated list of strings) as
  produced by `ClaudeCode.Utils.SystemPromptType.as_system_prompt/1`.

  ## Key Functions

    * `build_effective_system_prompt/1` — Builds the effective system prompt.
  """

  alias ClaudeCode.Utils.SystemPromptType

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @typedoc "Parameters for building the effective system prompt."
  @type build_params :: %{
          optional(:main_thread_agent_definition) => map() | nil,
          optional(:custom_system_prompt) => String.t() | nil,
          required(:default_system_prompt) => [String.t()],
          optional(:append_system_prompt) => String.t() | nil,
          optional(:override_system_prompt) => String.t() | nil,
          optional(:is_coordinator_mode) => boolean(),
          optional(:coordinator_prompt) => String.t() | nil,
          optional(:is_proactive_active) => boolean()
        }

  @doc """
  Builds the effective system prompt list from the given parameters.

  Returns a validated `SystemPrompt` (a non-empty list of non-empty strings).

  ## Parameters (map keys)

    * `:main_thread_agent_definition` — Optional agent definition map.
      Expected keys: `"systemPrompt"` (string) and optionally `"memory"`.
    * `:custom_system_prompt` — Optional custom prompt string.
    * `:default_system_prompt` — Required list of default prompt strings.
    * `:append_system_prompt` — Optional string to append at the end.
    * `:override_system_prompt` — When set, replaces everything else.
    * `:is_coordinator_mode` — `true` when coordinator mode is active.
    * `:coordinator_prompt` — The coordinator's system prompt string.
    * `:is_proactive_active` — `true` when proactive/kairos mode is active.
  """
  @spec build_effective_system_prompt(build_params()) :: SystemPromptType.t()
  def build_effective_system_prompt(params) when is_map(params) do
    override = Map.get(params, :override_system_prompt)
    default_sp = Map.get(params, :default_system_prompt, [])
    append_sp = Map.get(params, :append_system_prompt)
    custom_sp = Map.get(params, :custom_system_prompt)
    agent_def = Map.get(params, :main_thread_agent_definition)
    is_coordinator = Map.get(params, :is_coordinator_mode, false)
    coordinator_prompt = Map.get(params, :coordinator_prompt)
    is_proactive = Map.get(params, :is_proactive_active, false)

    parts =
      cond do
        # 0. Override replaces everything
        is_binary(override) and override != "" ->
          [override]

        # 1. Coordinator mode
        is_coordinator and is_nil(agent_def) and is_binary(coordinator_prompt) ->
          [coordinator_prompt | append_parts(append_sp)]

        true ->
          agent_sp = extract_agent_system_prompt(agent_def)

          base =
            cond do
              # Proactive mode: agent prompt appended to default
              agent_sp && is_proactive ->
                default_sp ++ ["\n# Custom Agent Instructions\n#{agent_sp}"]

              # Normal mode with agent: agent replaces default
              agent_sp ->
                [agent_sp]

              # Custom system prompt
              custom_sp && custom_sp != "" ->
                [custom_sp]

              # Default
              true ->
                default_sp
            end

          base ++ append_parts(append_sp)
      end

    SystemPromptType.as_system_prompt(parts)
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec extract_agent_system_prompt(map() | nil) :: String.t() | nil
  defp extract_agent_system_prompt(nil), do: nil

  defp extract_agent_system_prompt(agent_def) when is_map(agent_def) do
    # Agent definition maps may have snake_case or camelCase keys
    Map.get(agent_def, :system_prompt) ||
      Map.get(agent_def, "systemPrompt") ||
      Map.get(agent_def, :get_system_prompt)
  end

  @spec append_parts(String.t() | nil) :: [String.t()]
  defp append_parts(nil), do: []
  defp append_parts(""), do: []
  defp append_parts(s) when is_binary(s), do: [s]
end
