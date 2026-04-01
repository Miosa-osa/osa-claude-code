defmodule ClaudeCode.Utils.Hooks.HookHelpers do
  @moduledoc """
  Shared helpers used by prompt and agent hooks.

  Ported from: src/utils/hooks/hookHelpers.ts

  ## Hook response schema

  All prompt and agent hooks must return a JSON response conforming to:

      %{ok: boolean, reason?: string}

  ## Argument substitution

  The `add_arguments_to_prompt/2` function delegates to `ArgumentSubstitution`
  to replace `$ARGUMENTS`, `$ARGUMENTS[0]`, `$0`, etc. in the hook prompt
  template with the actual JSON input payload.

  ## Structured output enforcement

  `register_structured_output_enforcement/2` installs a session-scoped
  function hook on the `Stop` event that verifies the agent has called the
  `SyntheticOutput` tool before terminating.
  """

  alias ClaudeCode.Utils.Hooks.SessionHooks

  # The name of the synthetic output tool that agent/prompt hooks must call.
  @synthetic_output_tool_name "SyntheticOutput"

  # ── Hook response schema ────────────────────────────────────────────────────

  @doc """
  Returns the JSON Schema map for hook responses.

  Schema: `{ok: boolean, reason?: string}`
  """
  @spec hook_response_schema() :: map()
  def hook_response_schema do
    %{
      type: "object",
      properties: %{
        ok: %{type: "boolean", description: "Whether the condition was met"},
        reason: %{type: "string", description: "Reason, if the condition was not met"}
      },
      required: ["ok"],
      additionalProperties: false
    }
  end

  @doc """
  Validates a decoded JSON map against the hook response schema.

  Returns `{:ok, %{ok: boolean, reason: string | nil}}` or `{:error, reason}`.
  """
  @spec validate_hook_response(map()) :: {:ok, %{ok: boolean(), reason: String.t() | nil}} | {:error, String.t()}
  def validate_hook_response(data) when is_map(data) do
    case Map.fetch(data, "ok") do
      {:ok, ok} when is_boolean(ok) ->
        reason = Map.get(data, "reason")

        if not is_nil(reason) and not is_binary(reason) do
          {:error, "reason must be a string"}
        else
          {:ok, %{ok: ok, reason: reason}}
        end

      {:ok, _} ->
        {:error, "ok must be a boolean"}

      :error ->
        {:error, "missing required field: ok"}
    end
  end

  def validate_hook_response(_), do: {:error, "expected a JSON object"}

  # ── Argument substitution ───────────────────────────────────────────────────

  @doc """
  Substitutes `$ARGUMENTS` (and indexed variants like `$0`, `$ARGUMENTS[1]`)
  in a prompt template with the provided JSON input string.

  Delegates to `ClaudeCode.Utils.ArgumentSubstitution.substitute/2`.
  """
  @spec add_arguments_to_prompt(String.t(), String.t()) :: String.t()
  def add_arguments_to_prompt(prompt, json_input) do
    ClaudeCode.Utils.ArgumentSubstitution.substitute(prompt, json_input)
  rescue
    _ ->
      # Fallback: simple replacement of $ARGUMENTS if the module is not available
      String.replace(prompt, "$ARGUMENTS", json_input)
  end

  # ── Structured output tool ──────────────────────────────────────────────────

  @doc """
  Returns the name of the SyntheticOutput tool used by agent/prompt hooks.
  """
  @spec synthetic_output_tool_name() :: String.t()
  def synthetic_output_tool_name, do: @synthetic_output_tool_name

  @doc """
  Returns a map describing the StructuredOutput tool configured for hook
  responses.  The tool is designed so that agent hooks MUST call it exactly
  once to return their `{ok, reason?}` result.
  """
  @spec create_structured_output_tool() :: map()
  def create_structured_output_tool do
    %{
      name: @synthetic_output_tool_name,
      description:
        "Use this tool to return your verification result. You MUST call this tool exactly once at the end of your response.",
      input_schema: hook_response_schema()
    }
  end

  # ── Structured output enforcement ──────────────────────────────────────────

  @doc """
  Registers a function hook on the `Stop` event (no matcher) that verifies
  the agent called the `SyntheticOutput` tool before terminating.

  If the tool was NOT called, the hook returns `false`, causing the Stop event
  to surface an error message and prompt the agent to call the tool.

  The hook ID is returned so the caller can remove it if needed.
  """
  @spec register_structured_output_enforcement(function(), String.t()) :: String.t()
  def register_structured_output_enforcement(set_app_state, session_id) do
    error_msg = "You MUST call the #{@synthetic_output_tool_name} tool to complete this request. Call this tool now."

    callback = fn messages ->
      has_successful_tool_call?(messages, @synthetic_output_tool_name)
    end

    SessionHooks.add_function_hook(
      set_app_state,
      session_id,
      "Stop",
      "",
      callback,
      error_msg,
      timeout: 5_000
    )
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec has_successful_tool_call?([map()], String.t()) :: boolean()
  defp has_successful_tool_call?(messages, tool_name) do
    Enum.any?(messages, fn message ->
      case message do
        %{type: "tool_result", tool_name: ^tool_name} -> true
        %{type: :tool_result, tool_name: ^tool_name} -> true
        %{type: "attachment", attachment: %{type: "structured_output"}} -> true
        _ -> false
      end
    end)
  end
end
