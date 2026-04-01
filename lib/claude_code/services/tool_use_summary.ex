defmodule ClaudeCode.Services.ToolUseSummary do
  @moduledoc """
  Tool use summary generator.

  Generates human-readable single-line summaries of completed tool batches
  using the Haiku model. The summary is suitable for display as a progress
  label in a mobile app or status bar — it is concise (≤ ~30 characters),
  uses past tense, and names the most distinctive noun.

  ## Examples

      "Searched in auth/"
      "Fixed NPE in UserService"
      "Created signup endpoint"
      "Read config.json"
      "Ran failing tests"

  ## Failure behaviour

  Summaries are non-critical. If the Haiku query fails (network error,
  timeout, context-window overflow), `generate/1` returns `{:ok, nil}` so
  the caller can fall back to a generic label.

  Ported from: src/services/toolUseSummary/toolUseSummaryGenerator.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Types ─────────────────────────────────────────────────────────────────

  @type tool_info :: %{
          required(:name) => String.t(),
          required(:input) => term(),
          required(:output) => term()
        }

  @type generate_params :: %{
          required(:tools) => [tool_info()],
          optional(:last_assistant_text) => String.t() | nil,
          optional(:is_non_interactive_session) => boolean()
        }

  # ── System prompt ─────────────────────────────────────────────────────────

  @system_prompt """
  Write a short summary label describing what these tool calls accomplished. It appears as a single-line row in a mobile app and truncates around 30 characters, so think git-commit-subject, not sentence.

  Keep the verb in past tense and the most distinctive noun. Drop articles, connectors, and long location context first.

  Examples:
  - Searched in auth/
  - Fixed NPE in UserService
  - Created signup endpoint
  - Read config.json
  - Ran failing tests
  """

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Generate a human-readable summary for a completed batch of tool calls.

  Returns `{:ok, summary_text}` on success, `{:ok, nil}` if there are no
  tools or if generation fails, `{:error, reason}` for unrecoverable errors
  (rare — generation errors are swallowed and returned as `{:ok, nil}`).
  """
  @spec generate(params :: generate_params()) :: {:ok, String.t() | nil} | {:error, term()}
  def generate(%{tools: []}), do: {:ok, nil}

  def generate(%{tools: tools} = params) do
    try do
      tool_summaries =
        tools
        |> Enum.map(fn tool ->
          input_str = truncate_json(tool.input, 300)
          output_str = truncate_json(tool.output, 300)
          "Tool: #{tool.name}\nInput: #{input_str}\nOutput: #{output_str}"
        end)
        |> Enum.join("\n\n")

      last_text = Map.get(params, :last_assistant_text)

      context_prefix =
        if last_text do
          "User's intent (from assistant's last message): #{String.slice(last_text, 0, 200)}\n\n"
        else
          ""
        end

      user_prompt = "#{context_prefix}Tools completed:\n\n#{tool_summaries}\n\nLabel:"

      is_non_interactive = Map.get(params, :is_non_interactive_session, false)

      case query_haiku(user_prompt, is_non_interactive) do
        {:ok, text} when is_binary(text) and text != "" ->
          Analytics.log_event("tengu_tool_use_summary_generated", %{
            tool_count: length(tools)
          })

          {:ok, text}

        _ ->
          {:ok, nil}
      end
    rescue
      e ->
        Logger.warning("[ToolUseSummary] Generation failed: #{Exception.message(e)}")
        {:ok, nil}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp query_haiku(user_prompt, is_non_interactive) do
    query_fn = Application.get_env(:claude_code, :query_haiku_fn)

    if is_function(query_fn, 3) do
      query_fn.(@system_prompt, user_prompt, is_non_interactive)
    else
      # Default implementation using the API client
      do_query_haiku(user_prompt, is_non_interactive)
    end
  end

  defp do_query_haiku(user_prompt, _is_non_interactive) do
    case Application.get_env(:claude_code, :anthropic_client_fn) do
      f when is_function(f, 0) ->
        try do
          client = f.()

          response =
            client.messages_create(%{
              model: "claude-haiku-4-5",
              max_tokens: 64,
              system: @system_prompt,
              messages: [%{role: "user", content: user_prompt}]
            })

          case response do
            {:ok, %{content: content}} ->
              text =
                content
                |> Enum.filter(&(&1["type"] == "text"))
                |> Enum.map(& &1["text"])
                |> Enum.join("")
                |> String.trim()

              {:ok, if(text == "", do: nil, else: text)}

            _ ->
              {:ok, nil}
          end
        rescue
          _ -> {:ok, nil}
        end

      _ ->
        Logger.debug("[ToolUseSummary] No Haiku client configured; returning nil summary")
        {:ok, nil}
    end
  end

  defp truncate_json(value, max_length) do
    try do
      str = Jason.encode!(value)

      if String.length(str) <= max_length do
        str
      else
        String.slice(str, 0, max_length - 3) <> "..."
      end
    rescue
      _ -> "[unable to serialize]"
    end
  end
end
