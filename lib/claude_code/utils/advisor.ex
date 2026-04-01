defmodule ClaudeCode.Utils.Advisor do
  @moduledoc """
  Advisor tool support — type definitions, feature-flag checks, and instructions.

  Ported from: src/utils/advisor.ts

  ## Overview

  The advisor tool is a server-side tool backed by a stronger reviewer model.
  When enabled, the model can call the advisor to get guidance before and after
  substantive work.

  ## Key Functions

    * `is_advisor_block/1` — Returns true for advisor server tool use or result blocks.
    * `is_advisor_enabled/0` — Checks env/feature flags to determine if advisor is active.
    * `can_user_configure_advisor/0` — Whether the user can change the advisor model.
    * `model_supports_advisor/1` — Whether a given model identifier supports the advisor.
    * `is_valid_advisor_model/1` — Whether a model can serve as the advisor.
    * `get_advisor_usage/1` — Extracts advisor iteration usage from a usage map.
    * `advisor_tool_instructions/0` — Returns the prompt instructions for the advisor.
  """

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @typedoc "Server tool use block for the advisor."
  @type advisor_server_tool_use_block :: %{
          type: String.t(),
          # "server_tool_use"
          id: String.t(),
          name: String.t(),
          # "advisor"
          input: map()
        }

  @typedoc "Tool result block returned by the advisor."
  @type advisor_tool_result_block :: %{
          type: String.t(),
          # "advisor_tool_result"
          tool_use_id: String.t(),
          content: map()
        }

  @typedoc "Union of advisor block types."
  @type advisor_block :: advisor_server_tool_use_block() | advisor_tool_result_block()

  # ---------------------------------------------------------------------------
  # Block detection
  # ---------------------------------------------------------------------------

  @doc """
  Returns true if the given block is an advisor-related block.

  Accepts maps with string or atom keys.
  """
  @spec is_advisor_block(map()) :: boolean()
  def is_advisor_block(block) when is_map(block) do
    type = Map.get(block, :type) || Map.get(block, "type")
    name = Map.get(block, :name) || Map.get(block, "name")

    type == "advisor_tool_result" or
      (type == "server_tool_use" and name == "advisor")
  end

  def is_advisor_block(_), do: false

  # ---------------------------------------------------------------------------
  # Feature flags
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when the advisor tool is enabled.

  Checks (in order):
    1. `CLAUDE_CODE_DISABLE_ADVISOR_TOOL` env var → disabled.
    2. First-party-only betas must be included (Bedrock/Vertex excluded).
    3. The `tengu_sage_compass` feature flag `enabled` field.
  """
  @spec is_advisor_enabled() :: boolean()
  def is_advisor_enabled do
    not disable_advisor?() and
      should_include_first_party_betas?() and
      (get_advisor_config()[:enabled] || false)
  end

  @doc """
  Returns true when the user is allowed to configure the advisor model.
  """
  @spec can_user_configure_advisor() :: boolean()
  def can_user_configure_advisor do
    is_advisor_enabled() and (get_advisor_config()[:can_user_configure] || false)
  end

  @doc """
  Returns the experiment advisor models when advisor is enabled and
  user-configuration is not allowed.

  Returns `nil` otherwise.
  """
  @spec get_experiment_advisor_models() :: %{base_model: String.t(), advisor_model: String.t()} | nil
  def get_experiment_advisor_models do
    config = get_advisor_config()

    if is_advisor_enabled() and not can_user_configure_advisor() and
         config[:base_model] and config[:advisor_model] do
      %{base_model: config.base_model, advisor_model: config.advisor_model}
    else
      nil
    end
  end

  # ---------------------------------------------------------------------------
  # Model support checks
  # ---------------------------------------------------------------------------

  @doc """
  Returns true when `model` supports calling the advisor tool.
  """
  @spec model_supports_advisor(String.t()) :: boolean()
  def model_supports_advisor(model) when is_binary(model) do
    m = String.downcase(model)

    String.contains?(m, "opus-4-6") or
      String.contains?(m, "sonnet-4-6") or
      System.get_env("USER_TYPE") == "ant"
  end

  @doc """
  Returns true when `model` can serve as the advisor model.
  """
  @spec is_valid_advisor_model(String.t()) :: boolean()
  def is_valid_advisor_model(model) when is_binary(model) do
    m = String.downcase(model)

    String.contains?(m, "opus-4-6") or
      String.contains?(m, "sonnet-4-6") or
      System.get_env("USER_TYPE") == "ant"
  end

  # ---------------------------------------------------------------------------
  # Usage extraction
  # ---------------------------------------------------------------------------

  @doc """
  Extracts advisor iteration usage entries from a usage map.

  Returns a (possibly empty) list of usage maps that have `type: "advisor_message"`.
  """
  @spec get_advisor_usage(map()) :: [map()]
  def get_advisor_usage(usage) when is_map(usage) do
    iterations = Map.get(usage, :iterations) || Map.get(usage, "iterations")

    case iterations do
      list when is_list(list) ->
        Enum.filter(list, fn it ->
          type = Map.get(it, :type) || Map.get(it, "type")
          type == "advisor_message"
        end)

      _ ->
        []
    end
  end

  # ---------------------------------------------------------------------------
  # Instructions
  # ---------------------------------------------------------------------------

  @doc """
  Returns the advisor tool instructions string injected into the system prompt.
  """
  @spec advisor_tool_instructions() :: String.t()
  def advisor_tool_instructions do
    """
    # Advisor Tool

    You have access to an `advisor` tool backed by a stronger reviewer model. It takes NO parameters -- when you call it, your entire conversation history is automatically forwarded. The advisor sees the task, every tool call you've made, every result you've seen.

    Call advisor BEFORE substantive work -- before writing code, before committing to an interpretation, before building on an assumption. If the task requires orientation first (finding files, reading code, seeing what's there), do that, then call advisor. Orientation is not substantive work. Writing, editing, and declaring an answer are.

    Also call advisor:
    - When you believe the task is complete. BEFORE this call, make your deliverable durable: write the file, stage the change, save the result. The advisor call takes time; if the session ends during it, a durable result persists and an unwritten one doesn't.
    - When stuck -- errors recurring, approach not converging, results that don't fit.
    - When considering a change of approach.

    On tasks longer than a few steps, call advisor at least once before committing to an approach and once before declaring done. On short reactive tasks where the next action is dictated by tool output you just read, you don't need to keep calling -- the advisor adds most of its value on the first call, before the approach crystallizes.

    Give the advice serious weight. If you follow a step and it fails empirically, or you have primary-source evidence that contradicts a specific claim (the file says X, the code does Y), adapt. A passing self-test is not evidence the advice is wrong -- it's evidence your test doesn't check what the advice is checking.

    If you've already retrieved data pointing one way and the advisor points another: don't silently switch. Surface the conflict in one more advisor call -- "I found X, you suggest Y, which constraint breaks the tie?" The advisor saw your evidence but may have underweighted it; a reconcile call is cheaper than committing to the wrong branch.
    """
    |> String.trim()
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  @spec disable_advisor?() :: boolean()
  defp disable_advisor? do
    case System.get_env("CLAUDE_CODE_DISABLE_ADVISOR_TOOL") do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      _ -> true
    end
  end

  @spec should_include_first_party_betas?() :: boolean()
  defp should_include_first_party_betas? do
    # Bedrock and Vertex do not support first-party betas
    not use_bedrock?() and not use_vertex?() and not use_foundry?()
  end

  defp use_bedrock?, do: truthy_env?("CLAUDE_CODE_USE_BEDROCK")
  defp use_vertex?, do: truthy_env?("CLAUDE_CODE_USE_VERTEX")
  defp use_foundry?, do: truthy_env?("CLAUDE_CODE_USE_FOUNDRY")

  @spec truthy_env?(String.t()) :: boolean()
  defp truthy_env?(key) do
    case System.get_env(key) do
      nil -> false
      "" -> false
      "0" -> false
      "false" -> false
      _ -> true
    end
  end

  # Placeholder: in production this reads from the feature-flag service.
  @spec get_advisor_config() :: map()
  defp get_advisor_config do
    # TODO: integrate with ClaudeCode.Services.Analytics.Growthbook
    # For now returns defaults (advisor disabled).
    %{enabled: false, can_user_configure: false, base_model: nil, advisor_model: nil}
  end
end
