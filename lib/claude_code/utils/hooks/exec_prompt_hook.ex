defmodule ClaudeCode.Utils.Hooks.ExecPromptHook do
  @moduledoc """
  Execute a prompt-based hook using an LLM.

  Ported from: src/utils/hooks/execPromptHook.ts

  A prompt hook queries a small/fast model with the hook's prompt template
  (with `$ARGUMENTS` replaced by the JSON input) and expects a JSON response
  conforming to `{ok: boolean, reason?: string}`.

  ## Outcomes

  - `{:success, message}` — the `ok: true` condition was met.
  - `{:blocking, error}` — `ok: false`; the hook prevents the action.
  - `{:non_blocking_error, message}` — JSON parse failure or schema mismatch;
    logged but the action continues.
  - `{:cancelled}` — the abort signal fired or timeout elapsed.
  """

  require Logger

  alias ClaudeCode.Utils.Hooks.HookHelpers

  @default_timeout_ms 30_000

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Execute a prompt hook.

  ## Parameters

  - `hook` — the prompt hook config (must have a `:prompt` key).
  - `hook_name` — human-readable name for logging and attachment messages.
  - `hook_event` — the hook event string.
  - `json_input` — the JSON payload passed to the hook.
  - `signal` — an abort reference (can be `nil`).
  - `tool_use_context` — context map from the tool use runtime.
  - `messages` — optional prior conversation history.
  - `tool_use_id` — optional tool use ID (generated if absent).

  Returns a hook result tagged tuple.
  """
  @spec exec_prompt_hook(map(), String.t(), String.t(), String.t(), term(), map(), [map()], String.t() | nil) ::
          {:success, map()}
          | {:blocking, map()}
          | {:non_blocking_error, map()}
          | {:cancelled}
  def exec_prompt_hook(hook, hook_name, hook_event, json_input, _signal, tool_use_context, messages \\ [], tool_use_id \\ nil) do
    effective_tool_use_id = tool_use_id || "hook-#{:crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower)}"

    try do
      processed_prompt = HookHelpers.add_arguments_to_prompt(hook.prompt, json_input)

      Logger.debug("Hooks: Processing prompt hook with prompt: #{processed_prompt}")

      timeout_ms = if hook[:timeout], do: hook.timeout * 1_000, else: @default_timeout_ms

      messages_to_query =
        if messages && messages != [] do
          messages ++ [%{type: "user", content: processed_prompt}]
        else
          [%{type: "user", content: processed_prompt}]
        end

      Logger.debug("Hooks: Querying model with #{length(messages_to_query)} messages")

      system_prompt = """
      You are evaluating a hook in Claude Code.

      Your response must be a JSON object matching one of the following schemas:
      1. If the condition is met, return: {"ok": true}
      2. If the condition is not met, return: {"ok": false, "reason": "Reason for why it is not met"}
      """

      model = Map.get(hook, :model) || get_small_fast_model(tool_use_context)

      case query_model_without_streaming(messages_to_query, system_prompt, model, timeout_ms, tool_use_context) do
        {:cancelled} ->
          {:cancelled}

        {:error, error_msg} ->
          Logger.debug("Hooks: Prompt hook error: #{error_msg}")
          {:non_blocking_error,
           %{
             hook: hook,
             outcome: :non_blocking_error,
             message: build_error_attachment(hook_name, effective_tool_use_id, hook_event, error_msg, "")
           }}

        {:ok, content} ->
          Logger.debug("Hooks: Model response: #{content}")
          full_response = String.trim(content)

          case Jason.decode(full_response) do
            {:error, _} ->
              Logger.debug("Hooks: error parsing response as JSON: #{full_response}")
              {:non_blocking_error,
               %{
                 hook: hook,
                 outcome: :non_blocking_error,
                 message: build_error_attachment(hook_name, effective_tool_use_id, hook_event, "JSON validation failed", full_response)
               }}

            {:ok, json} ->
              case HookHelpers.validate_hook_response(json) do
                {:error, reason} ->
                  Logger.debug("Hooks: model response does not conform to expected schema: #{reason}")
                  {:non_blocking_error,
                   %{
                     hook: hook,
                     outcome: :non_blocking_error,
                     message: build_error_attachment(hook_name, effective_tool_use_id, hook_event, "Schema validation failed: #{reason}", full_response)
                   }}

                {:ok, %{ok: false, reason: reason}} ->
                  Logger.debug("Hooks: Prompt hook condition was not met: #{reason}")
                  {:blocking,
                   %{
                     hook: hook,
                     outcome: :blocking,
                     blocking_error: %{
                       blocking_error: "Prompt hook condition was not met: #{reason}",
                       command: hook.prompt
                     },
                     prevent_continuation: true,
                     stop_reason: reason
                   }}

                {:ok, %{ok: true}} ->
                  Logger.debug("Hooks: Prompt hook condition was met")
                  {:success,
                   %{
                     hook: hook,
                     outcome: :success,
                     message:
                       %{
                         type: :attachment,
                         attachment: %{
                           type: :hook_success,
                           hook_name: hook_name,
                           tool_use_id: effective_tool_use_id,
                           hook_event: hook_event,
                           content: ""
                         }
                       }
                   }}
              end
          end
      end
    rescue
      error ->
        error_msg = Exception.message(error)
        Logger.debug("Hooks: Prompt hook error: #{error_msg}")
        {:non_blocking_error,
         %{
           hook: hook,
           outcome: :non_blocking_error,
           message: build_error_attachment(hook_name, "hook-error", hook_event, "Error executing prompt hook: #{error_msg}", "")
         }}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec query_model_without_streaming([map()], String.t(), String.t(), non_neg_integer(), map()) ::
          {:ok, String.t()} | {:error, String.t()} | {:cancelled}
  defp query_model_without_streaming(messages, system_prompt, model, timeout_ms, _tool_use_context) do
    task =
      Task.async(fn ->
        ClaudeCode.Services.API.query_without_streaming(%{
          messages: messages,
          system_prompt: system_prompt,
          model: model
        })
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task) do
      {:ok, {:ok, response}} ->
        content = extract_text_content(response)
        {:ok, content}

      {:ok, {:error, reason}} ->
        {:error, inspect(reason)}

      nil ->
        {:cancelled}
    end
  rescue
    _ ->
      {:error, "query_model_without_streaming not available"}
  end

  @spec extract_text_content(map()) :: String.t()
  defp extract_text_content(%{message: %{content: content}}) when is_list(content) do
    content
    |> Enum.filter(&(&1[:type] == "text"))
    |> Enum.map_join("", & &1[:text])
  end

  defp extract_text_content(%{message: %{content: content}}) when is_binary(content) do
    content
  end

  defp extract_text_content(_), do: ""

  @spec get_small_fast_model(map()) :: String.t()
  defp get_small_fast_model(_context) do
    ClaudeCode.Utils.Model.get_small_fast_model()
  rescue
    _ -> "claude-haiku-4-5"
  end

  @spec build_error_attachment(String.t(), String.t(), String.t(), String.t(), String.t()) :: map()
  defp build_error_attachment(hook_name, tool_use_id, hook_event, stderr, stdout) do
    %{
      type: :attachment,
      attachment: %{
        type: :hook_non_blocking_error,
        hook_name: hook_name,
        tool_use_id: tool_use_id,
        hook_event: hook_event,
        stderr: stderr,
        stdout: stdout,
        exit_code: 1
      }
    }
  end
end
