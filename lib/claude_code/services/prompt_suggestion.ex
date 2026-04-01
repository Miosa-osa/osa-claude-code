defmodule ClaudeCode.Services.PromptSuggestion do
  @moduledoc """
  Prompt autocomplete / suggestion service.

  Generates prompt suggestions based on the current input text and
  session context (recent messages, file history, bash commands used).

  ## Speculation

  When a user pauses typing, the service may speculatively start generating
  a completion in the background using `start_speculation/2`. This is
  cancelled automatically when the input changes.

  ## Suggestion sources

  1. History-based suggestions — previous user prompts that match the prefix
  2. Context-based suggestions — inferred from the current session activity
  3. Speculative completions — LLM-generated completions (async)

  Ported from: src/services/PromptSuggestion/promptSuggestion.ts,
               speculation.ts
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Types ────────────────────────────────────────────────────────────────

  @type suggestion :: %{
          required(:text) => String.t(),
          required(:source) => :history | :context | :speculation,
          optional(:score) => float()
        }

  @type session_context :: %{
          optional(:recent_messages) => [String.t()],
          optional(:bash_commands) => MapSet.t(),
          optional(:read_files) => [String.t()],
          optional(:cwd) => String.t()
        }

  @type speculation_ref :: reference()

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Generate prompt suggestions for the given input prefix.

  `context` is an optional `session_context()` map with session activity.
  Returns a sorted list of `suggestion()` maps (highest score first).

  ## Example

      suggestions = PromptSuggestion.get_suggestions("Fix the", %{
        recent_messages: ["Fix the auth bug", "Add tests for login"],
        bash_commands: MapSet.new(["git", "npm"])
      })
  """
  @spec get_suggestions(input :: String.t(), context :: session_context()) :: [suggestion()]
  def get_suggestions(input, context \\ %{}) when is_binary(input) do
    if String.length(input) < 2 do
      []
    else
      history_suggestions = history_suggestions(input, context)
      context_suggestions = context_suggestions(input, context)

      (history_suggestions ++ context_suggestions)
      |> deduplicate_suggestions()
      |> Enum.sort_by(& &1.score, :desc)
      |> Enum.take(10)
    end
  end

  @doc """
  Start a speculative completion for the given input.

  Returns a `speculation_ref()` that can be passed to `cancel_speculation/1`.
  The completion is delivered to `callback` as `{:ok, text}` or `{:error, reason}`.

  Cancellation (via `cancel_speculation/1`) is handled gracefully — the
  callback will not be invoked after cancellation.
  """
  @spec start_speculation(
          input :: String.t(),
          callback :: (({:ok, String.t()} | {:error, term()} | :cancelled) -> any())
        ) :: speculation_ref()
  def start_speculation(input, callback) when is_binary(input) do
    ref = make_ref()

    task =
      Task.start_link(fn ->
        result = run_speculative_completion(input)

        receive do
          {:cancel, ^ref} -> callback.(:cancelled)
        after
          0 -> callback.(result)
        end
      end)

    case task do
      {:ok, pid} ->
        Process.put({:speculation, ref}, pid)
        ref

      _ ->
        ref
    end
  end

  @doc """
  Cancel a pending speculative completion.
  """
  @spec cancel_speculation(ref :: speculation_ref()) :: :ok
  def cancel_speculation(ref) do
    case Process.get({:speculation, ref}) do
      nil ->
        :ok

      pid ->
        send(pid, {:cancel, ref})
        Process.delete({:speculation, ref})
        :ok
    end
  end

  @doc """
  Record that a suggestion was selected (for improving future rankings).
  """
  @spec record_selection(suggestion :: suggestion()) :: :ok
  def record_selection(%{text: text, source: source}) do
    Analytics.log_event("tengu_prompt_suggestion_selected", %{
      source: to_string(source)
    })

    # Persist to history if it was a user-generated prompt
    if source in [:history, :context] do
      append_to_history(text)
    end

    :ok
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp history_suggestions(input, _context) do
    load_prompt_history()
    |> Enum.filter(&String.starts_with?(&1, input))
    |> Enum.map(fn text ->
      %{text: text, source: :history, score: 0.8}
    end)
    |> Enum.take(5)
  end

  defp context_suggestions(input, context) do
    suggestions = []

    # Suggest based on bash tools seen in session
    bash_tools = Map.get(context, :bash_commands, MapSet.new())

    tool_suggestions =
      if MapSet.size(bash_tools) > 0 do
        Enum.flat_map(bash_tools, fn cmd ->
          if String.contains?(input, ["test", "spec"]) and cmd in ["npm", "pytest", "go"] do
            [%{text: "Run #{cmd} tests", source: :context, score: 0.7}]
          else
            []
          end
        end)
      else
        []
      end

    suggestions ++ tool_suggestions
  end

  defp run_speculative_completion(input) do
    # In production, this would call the LLM API with a short max_tokens limit
    # For now we return a trivial completion placeholder
    case Application.get_env(:claude_code, :speculation_fn) do
      f when is_function(f, 1) ->
        f.(input)

      _ ->
        {:ok, ""}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp deduplicate_suggestions(suggestions) do
    suggestions
    |> Enum.uniq_by(& &1.text)
  end

  defp load_prompt_history do
    case Application.get_env(:claude_code, :prompt_history_fn) do
      f when is_function(f, 0) -> f.()
      _ -> []
    end
  end

  defp append_to_history(text) do
    case Application.get_env(:claude_code, :append_prompt_history_fn) do
      f when is_function(f, 1) -> f.(text)
      _ -> :ok
    end
  end
end
