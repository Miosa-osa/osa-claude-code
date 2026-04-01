defmodule ClaudeCode.Utils.Permissions.PermissionExplainer do
  @moduledoc """
  AI-powered permission explanation using a small fast model.

  Ported from: src/utils/permissions/permissionExplainer.ts

  When a permission prompt is shown to the user, this module can query the
  Haiku model with structured output to generate a brief, contextual
  explanation of:

  - What the command / tool call does
  - Why Claude is running it (reasoning)
  - What could go wrong
  - A risk level (`LOW`, `MEDIUM`, or `HIGH`)

  The feature is enabled by default and can be disabled by setting
  `permission_explainer_enabled: false` in the global config.

  ## Risk levels

  | Level    | Meaning                            |
  |----------|------------------------------------|
  | `"LOW"`  | Safe development workflows         |
  | `"MEDIUM"` | Recoverable changes              |
  | `"HIGH"` | Dangerous or irreversible          |
  """

  require Logger

  @type risk_level :: String.t()

  @type permission_explanation :: %{
          risk_level: risk_level(),
          explanation: String.t(),
          reasoning: String.t(),
          risk: String.t()
        }

  @risk_level_numeric %{"LOW" => 1, "MEDIUM" => 2, "HIGH" => 3}

  @system_prompt "Analyze shell commands and explain what they do, why you're running them, and potential risks."

  @explain_command_tool %{
    name: "explain_command",
    description: "Provide an explanation of a shell command",
    input_schema: %{
      type: "object",
      properties: %{
        explanation: %{
          type: "string",
          description: "What this command does (1-2 sentences)"
        },
        reasoning: %{
          type: "string",
          description:
            "Why YOU are running this command. Start with \"I\" - e.g. \"I need to check the file contents\""
        },
        risk: %{
          type: "string",
          description: "What could go wrong, under 15 words"
        },
        risk_level: %{
          type: "string",
          enum: ["LOW", "MEDIUM", "HIGH"],
          description:
            "LOW (safe dev workflows), MEDIUM (recoverable changes), HIGH (dangerous/irreversible)"
        }
      },
      required: ["explanation", "reasoning", "risk", "risk_level"]
    }
  }

  @doc """
  Returns true when the permission explainer feature is enabled.

  Reads `permission_explainer_enabled` from the global config; defaults to
  `true` when not explicitly set to `false`.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    case ClaudeCode.Utils.Config.get_global_config() do
      %{permission_explainer_enabled: false} -> false
      _ -> true
    end
  rescue
    _ -> true
  end

  @doc """
  Generates a permission explanation for the given tool call.

  Returns `{:ok, explanation}` on success, `:disabled` when the feature is
  off, or `{:error, reason}` when the request fails or is aborted.

  `messages` is the recent conversation history used to provide "why" context.
  """
  @spec generate_explanation(%{
          tool_name: String.t(),
          tool_input: term(),
          tool_description: String.t() | nil,
          messages: list() | nil
        }) :: {:ok, permission_explanation()} | :disabled | {:error, term()}
  def generate_explanation(params) do
    unless enabled?() do
      :disabled
    else
      do_generate(params)
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec do_generate(map()) :: {:ok, permission_explanation()} | {:error, term()}
  defp do_generate(%{tool_name: tool_name, tool_input: tool_input} = params) do
    start_ms = System.monotonic_time(:millisecond)

    formatted_input = format_tool_input(tool_input)
    tool_description = params[:tool_description]
    messages = params[:messages] || []

    conversation_context = extract_conversation_context(messages)

    user_prompt = """
    Tool: #{tool_name}
    #{if tool_description, do: "Description: #{tool_description}\n", else: ""}
    Input:
    #{formatted_input}
    #{if conversation_context != "", do: "\nRecent conversation context:\n#{conversation_context}", else: ""}

    Explain this command in context.
    """

    # Side-query to the small/fast model with forced tool choice
    result =
      ClaudeCode.Services.API.side_query(%{
        system: @system_prompt,
        messages: [%{role: "user", content: user_prompt}],
        tools: [@explain_command_tool],
        tool_choice: %{type: "tool", name: "explain_command"},
        query_source: "permission_explainer"
      })

    latency_ms = System.monotonic_time(:millisecond) - start_ms

    case result do
      {:ok, response} ->
        tool_use =
          Enum.find(response.content, fn c -> Map.get(c, :type) == "tool_use" end)

        if tool_use do
          parse_and_return(tool_use.input, tool_name, latency_ms)
        else
          Logger.debug("Permission explainer: no tool-use block in response")
          {:error, :no_structured_output}
        end

      {:error, reason} ->
        Logger.warning("Permission explainer error: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e ->
      {:error, e}
  end

  @spec parse_and_return(map(), String.t(), non_neg_integer()) ::
          {:ok, permission_explanation()} | {:error, term()}
  defp parse_and_return(input, tool_name, latency_ms) do
    required_fields = ["explanation", "reasoning", "risk", "risk_level"]
    risk_levels = ["LOW", "MEDIUM", "HIGH"]

    if Enum.all?(required_fields, &Map.has_key?(input, &1)) and
         input["risk_level"] in risk_levels do
      explanation = %{
        risk_level: input["risk_level"],
        explanation: input["explanation"],
        reasoning: input["reasoning"],
        risk: input["risk"]
      }

      Logger.debug(
        "Permission explainer: #{explanation.risk_level} risk for #{tool_name} (#{latency_ms}ms)"
      )

      {:ok, explanation}
    else
      Logger.debug("Permission explainer: schema validation failed for #{tool_name}")
      {:error, :schema_validation_failed}
    end
  end

  @spec format_tool_input(term()) :: String.t()
  defp format_tool_input(input) when is_binary(input), do: input

  defp format_tool_input(input) do
    Jason.encode!(input, pretty: true)
  rescue
    _ -> inspect(input)
  end

  @spec extract_conversation_context(list(), non_neg_integer()) :: String.t()
  defp extract_conversation_context(messages, max_chars \\ 1000) do
    messages
    |> Enum.filter(&(&1.type == "assistant"))
    |> Enum.take(-3)
    |> Enum.reverse()
    |> Enum.reduce_while({"", 0}, fn msg, {acc, total} ->
      text =
        msg.message.content
        |> Enum.filter(&(&1.type == "text"))
        |> Enum.map_join(" ", & &1.text)

      if text != "" and total < max_chars do
        remaining = max_chars - total
        truncated = String.slice(text, 0, remaining)
        {:cont, {acc <> truncated <> "\n\n", total + String.length(truncated)}}
      else
        {:halt, {acc, total}}
      end
    end)
    |> elem(0)
    |> String.trim()
  end

  @doc "Returns the numeric representation of a risk level for analytics."
  @spec risk_level_numeric(risk_level()) :: pos_integer()
  def risk_level_numeric(level), do: Map.get(@risk_level_numeric, level, 1)
end
