defmodule ClaudeCode.Utils.Permissions.PermissionPromptToolResult do
  @moduledoc """
  Schema and normalisation for MCP permission-prompt tool results.

  Ported from: src/utils/permissions/PermissionPromptToolResultSchema.ts

  When an MCP host intercepts a permission prompt it responds with a structured
  allow/deny decision.  This module:

  1. Defines the input/output schemas for the `PermissionPromptTool`.
  2. Provides `to_permission_decision/4` which converts the raw tool result
     into the typed `PermissionDecision` used internally.

  ## Input schema

  ```json
  {
    "tool_name": "Bash",
    "input": { "command": "ls -la" },
    "tool_use_id": "toolu_01abc"  // optional
  }
  ```

  ## Output schema (allow)

  ```json
  {
    "behavior": "allow",
    "updated_input": {},
    "updated_permissions": [],   // optional
    "tool_use_id": "...",        // optional
    "decision_classification": "user_temporary"  // optional
  }
  ```

  ## Output schema (deny)

  ```json
  {
    "behavior": "deny",
    "message": "User rejected",
    "interrupt": false,   // optional
    "tool_use_id": "...", // optional
    "decision_classification": "user_reject"  // optional
  }
  ```
  """

  alias ClaudeCode.Utils.Permissions.PermissionUpdate

  @valid_decision_classifications ["user_temporary", "user_permanent", "user_reject"]

  @doc """
  Validates an output map from a permission-prompt MCP tool.

  Returns `{:ok, output}` with the normalised map, or `{:error, reason}`.
  """
  @spec validate_output(map()) :: {:ok, map()} | {:error, String.t()}
  def validate_output(%{"behavior" => "allow"} = output) do
    with :ok <- validate_updated_input(output) do
      normalised = %{
        behavior: :allow,
        updated_input: Map.get(output, "updated_input", %{}),
        updated_permissions: parse_updated_permissions(output),
        tool_use_id: Map.get(output, "tool_use_id"),
        decision_classification: parse_classification(output)
      }

      {:ok, normalised}
    end
  end

  def validate_output(%{"behavior" => "deny"} = output) do
    message = Map.get(output, "message", "")

    normalised = %{
      behavior: :deny,
      message: message,
      interrupt: Map.get(output, "interrupt", false),
      tool_use_id: Map.get(output, "tool_use_id"),
      decision_classification: parse_classification(output)
    }

    {:ok, normalised}
  end

  def validate_output(%{behavior: "allow"} = output), do: validate_output(stringify_keys(output))
  def validate_output(%{behavior: "deny"} = output), do: validate_output(stringify_keys(output))

  def validate_output(other) do
    {:error, "Unknown permission-prompt output: #{inspect(other)}"}
  end

  @doc """
  Converts a normalised permission-prompt tool result into the internal
  `PermissionDecision` format.

  When the result is `:allow`, any `updated_permissions` are applied to the
  context via `apply_updates/2`.  When the result includes `interrupt: true`,
  the caller should abort the current agent turn.
  """
  @spec to_permission_decision(map(), String.t(), map(), map()) :: map()
  def to_permission_decision(result, tool_name, original_input, tool_use_context) do
    decision_reason = {:permission_prompt_tool, tool_name, result}

    case result do
      %{behavior: :allow} ->
        # Apply any permission updates to the in-memory context
        if result.updated_permissions do
          update_context(result.updated_permissions, tool_use_context)
        end

        # Mobile clients send {} to satisfy the schema; treat as "use original"
        effective_input =
          if map_size(result.updated_input) > 0,
            do: result.updated_input,
            else: original_input

        %{
          behavior: :allow,
          updated_input: effective_input,
          decision_reason: decision_reason
        }

      %{behavior: :deny} ->
        if result.interrupt do
          # Signal to caller that the agent turn should be aborted
          abort_agent(tool_use_context)
        end

        Map.merge(result, %{decision_reason: decision_reason})
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec validate_updated_input(map()) :: :ok | {:error, String.t()}
  defp validate_updated_input(output) do
    ui = Map.get(output, "updated_input")

    cond do
      is_nil(ui) -> {:error, "allow result missing updated_input"}
      is_map(ui) -> :ok
      true -> {:error, "allow result updated_input must be an object"}
    end
  end

  @spec parse_updated_permissions(map()) :: [map()] | nil
  defp parse_updated_permissions(output) do
    case Map.get(output, "updated_permissions") do
      nil ->
        nil

      perms when is_list(perms) ->
        # Best-effort parse; malformed entries are dropped silently
        Enum.flat_map(perms, fn p ->
          case PermissionUpdate.parse_update(p) do
            {:ok, update} -> [update]
            _ -> []
          end
        end)

      _ ->
        nil
    end
  end

  @spec parse_classification(map()) :: String.t() | nil
  defp parse_classification(output) do
    val = Map.get(output, "decision_classification")
    if val in @valid_decision_classifications, do: val, else: nil
  end

  @spec update_context([map()], map()) :: :ok
  defp update_context(updates, tool_use_context) do
    # Apply updates to the live permission context via set_app_state
    if function_exported?(tool_use_context.__struct__, :set_app_state, 2) do
      tool_use_context.set_app_state.(fn prev ->
        new_context = PermissionUpdate.apply_updates(prev.tool_permission_context, updates)
        %{prev | tool_permission_context: new_context}
      end)
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec abort_agent(map()) :: :ok
  defp abort_agent(tool_use_context) do
    # Signal abort; in practice this sends an AbortSignal in the TS source.
    if function_exported?(tool_use_context.__struct__, :abort, 1) do
      tool_use_context.abort.()
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec stringify_keys(map()) :: map()
  defp stringify_keys(map) do
    Map.new(map, fn {k, v} -> {Atom.to_string(k), v} end)
  end
end
