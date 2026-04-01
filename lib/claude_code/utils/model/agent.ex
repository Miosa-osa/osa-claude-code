defmodule ClaudeCode.Utils.Model.Agent do
  @moduledoc """
  Agent (sub-agent) model resolution.

  Ported from: src/utils/model/agent.ts

  ## Responsibilities

  - Define valid model options for sub-agents (`AGENT_MODEL_OPTIONS`).
  - Resolve the effective model string for a sub-agent, inheriting the parent
    model's Bedrock cross-region prefix when appropriate.
  - Provide the default sub-agent model setting (`"inherit"`).

  ## Bedrock region prefix inheritance

  On Bedrock, when a parent model has a cross-region inference prefix
  (e.g., `"eu."`, `"us."`), sub-agents using alias models (`"sonnet"`,
  `"haiku"`, `"opus"`) inherit that prefix.  This ensures sub-agents use
  the same region as the parent, which is required when IAM permissions are
  scoped to specific cross-region inference profiles.

  If the agent config explicitly pins to a full model ID that already carries
  its own region prefix (e.g., `"eu.anthropic.…"`), that prefix is preserved
  unchanged.
  """

  alias ClaudeCode.Utils.Model.Aliases
  alias ClaudeCode.Utils.Model.Bedrock
  alias ClaudeCode.Utils.Model.Model
  alias ClaudeCode.Utils.Model.Providers

  @type permission_mode :: :default | :plan | :accept_edits | :bypass_permissions

  @agent_model_options Aliases.model_aliases() ++ ["inherit"]
  @type agent_model_alias :: String.t()

  @type agent_model_option :: %{
          required(:value) => agent_model_alias(),
          required(:label) => String.t(),
          required(:description) => String.t()
        }

  # ── Public API ─────────────────────────────────────────────────────────

  @doc "Return the list of valid agent model option strings."
  @spec agent_model_options() :: [agent_model_alias()]
  def agent_model_options, do: @agent_model_options

  @doc "Return `\"inherit\"` — the default sub-agent model setting."
  @spec get_default_subagent_model() :: String.t()
  def get_default_subagent_model, do: "inherit"

  @doc """
  Return the effective model string for a sub-agent.

  Resolution order:

  1. `CLAUDE_CODE_SUBAGENT_MODEL` env var (highest priority).
  2. `tool_specified_model` — if the alias matches the parent tier, return the
     parent model string unchanged.
  3. `agent_model` (or `"inherit"` when absent) — if `"inherit"`, apply runtime
     main-loop model resolution; if an alias matches parent tier, return parent
     model; otherwise resolve the alias.
  4. Apply Bedrock region prefix from parent when on Bedrock and the resolved
     model doesn't already have its own region prefix.
  """
  @spec get_agent_model(
          String.t() | nil,
          String.t(),
          String.t() | nil,
          permission_mode() | nil
        ) :: String.t()
  def get_agent_model(agent_model, parent_model, tool_specified_model \\ nil, permission_mode \\ nil) do
    if System.get_env("CLAUDE_CODE_SUBAGENT_MODEL") do
      Model.parse_user_specified_model(System.get_env("CLAUDE_CODE_SUBAGENT_MODEL"))
    else
      parent_region_prefix = Bedrock.get_bedrock_region_prefix(parent_model)

      apply_parent_prefix = fn resolved, original_spec ->
        if parent_region_prefix && Providers.get_api_provider() == :bedrock do
          if Bedrock.get_bedrock_region_prefix(original_spec) do
            # Explicit region prefix on the spec — preserve it
            resolved
          else
            Bedrock.apply_bedrock_region_prefix(resolved, parent_region_prefix)
          end
        else
          resolved
        end
      end

      if tool_specified_model do
        if alias_matches_parent_tier?(tool_specified_model, parent_model) do
          parent_model
        else
          model = Model.parse_user_specified_model(tool_specified_model)
          apply_parent_prefix.(model, tool_specified_model)
        end
      else
        effective_agent = agent_model || get_default_subagent_model()

        cond do
          effective_agent == "inherit" ->
            Model.get_runtime_main_loop_model(%{
              permission_mode: permission_mode || :default,
              main_loop_model: parent_model,
              exceeds_200k_tokens: false
            })

          alias_matches_parent_tier?(effective_agent, parent_model) ->
            parent_model

          true ->
            model = Model.parse_user_specified_model(effective_agent)
            apply_parent_prefix.(model, effective_agent)
        end
      end
    end
  end

  @doc "Return a human-readable label for an agent model setting."
  @spec get_agent_model_display(String.t() | nil) :: String.t()
  def get_agent_model_display(nil), do: "Inherit from parent (default)"
  def get_agent_model_display("inherit"), do: "Inherit from parent"

  def get_agent_model_display(model) do
    String.upcase(String.slice(model, 0, 1)) <> String.slice(model, 1..-1//1)
  end

  @doc "Return the available model options for the agent model picker."
  @spec get_agent_model_options() :: [agent_model_option()]
  def get_agent_model_options do
    [
      %{
        value: "sonnet",
        label: "Sonnet",
        description: "Balanced performance - best for most agents"
      },
      %{
        value: "opus",
        label: "Opus",
        description: "Most capable for complex reasoning tasks"
      },
      %{
        value: "haiku",
        label: "Haiku",
        description: "Fast and efficient for simple tasks"
      },
      %{
        value: "inherit",
        label: "Inherit from parent",
        description: "Use the same model as the main conversation"
      }
    ]
  end

  # ── Private ────────────────────────────────────────────────────────────

  # Check if a bare family alias (opus/sonnet/haiku) matches the parent
  # model's tier so the subagent can inherit the exact parent model string.
  defp alias_matches_parent_tier?(alias_str, parent_model) do
    canonical = Model.get_canonical_name(parent_model)

    case String.downcase(alias_str) do
      "opus" -> String.contains?(canonical, "opus")
      "sonnet" -> String.contains?(canonical, "sonnet")
      "haiku" -> String.contains?(canonical, "haiku")
      _ -> false
    end
  end
end
