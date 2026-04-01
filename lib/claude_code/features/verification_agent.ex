defmodule ClaudeCode.Features.VerificationAgent do
  @moduledoc """
  Verification sub-agent — spawns after task completion to sanity-check the
  result and report a confidence score.

  Ported from the `VERIFICATION_AGENT` feature flag in the original TypeScript
  source (prompt guidance in `src/constants/prompts.ts`; wiring in query.ts).

  ## What it does

  After the main agent finishes a task (i.e., produces an `end_turn` with no
  outstanding tool calls), the verification agent is spawned as a background
  `Agent.Server`.  It receives:

  - The original user request
  - The final assistant response
  - Any tool call summary (file paths written, commands run)

  It returns a structured JSON verdict:

      {
        "verdict": "pass" | "partial" | "fail",
        "confidence": 0.0..1.0,
        "issues": ["..."],
        "suggestions": ["..."]
      }

  The result is published to `ClaudeCode.PubSub` topic
  `"verification:<session_id>"` so the UI can surface it without blocking the
  main conversation.

  ## Guard

  The agent only spawns when the `verification_agent` feature flag is enabled.
  Use `ClaudeCode.Features.VerificationAgent.spawn_if_enabled/3` from the query
  loop's completion handler.
  """

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.Features.Flags
  alias ClaudeCode.Services.API.Auth

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type verdict :: :pass | :partial | :fail

  @type result :: %{
          verdict: verdict(),
          confidence: float(),
          issues: [String.t()],
          suggestions: [String.t()]
        }

  @type spawn_opts :: %{
          optional(:session_id) => String.t(),
          optional(:model) => String.t(),
          optional(:auth) => Auth.t(),
          optional(:working_directory) => String.t(),
          optional(:timeout_ms) => pos_integer()
        }

  # Default timeout — verification is lightweight so 3 min is generous.
  @default_timeout_ms 180_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Spawn the verification agent if the feature flag is enabled.

  Returns `{:ok, agent_id}` when the agent is launched (it runs in the
  background), `{:skip, :flag_disabled}` when the flag is off, or
  `{:error, reason}` on spawn failure.

  The caller does not need to wait for the agent; it publishes its result via
  PubSub on completion.

  ## Parameters

  - `user_request` — the original user turn text
  - `assistant_response` — the final assistant text from the query loop
  - `tool_summary` — optional summary of tool calls made (file writes, bash commands)
  - `opts` — `spawn_opts` map; inherits current auth from env when not provided
  """
  @spec spawn_if_enabled(String.t(), String.t(), String.t() | nil, spawn_opts()) ::
          {:ok, String.t()} | {:skip, :flag_disabled} | {:error, term()}
  def spawn_if_enabled(user_request, assistant_response, tool_summary \\ nil, opts \\ %{}) do
    if Flags.enabled?(:verification_agent) do
      do_spawn(user_request, assistant_response, tool_summary, opts)
    else
      {:skip, :flag_disabled}
    end
  end

  @doc """
  Build the verification prompt given the task context.

  Exposed for testing and for callers that want to inspect what the agent
  will receive without spawning it.
  """
  @spec build_prompt(String.t(), String.t(), String.t() | nil) :: String.t()
  def build_prompt(user_request, assistant_response, tool_summary) do
    tool_section =
      if tool_summary && tool_summary != "" do
        "\n\n## Tool calls made\n\n#{tool_summary}"
      else
        ""
      end

    """
    You are a verification sub-agent. Your only job is to review whether the
    assistant's response fully and correctly satisfies the user's request.

    ## Original user request

    #{user_request}

    ## Assistant response

    #{assistant_response}#{tool_section}

    ## Your task

    Review the response critically. Check for:
    - Completeness — does it address all parts of the request?
    - Correctness — are the facts, code, or reasoning accurate?
    - Missing edge cases — are there obvious scenarios not handled?
    - Quality — is the response clear and well-structured?

    Reply with a JSON object on a single line, no markdown fences:

    {"verdict":"pass|partial|fail","confidence":0.0,"issues":[],"suggestions":[]}

    Field rules:
    - `verdict`: "pass" (fully satisfies), "partial" (mostly satisfies with gaps),
      "fail" (major issues or did not address the request)
    - `confidence`: float 0.0–1.0 expressing how certain you are of your verdict
    - `issues`: list of strings describing specific problems found (empty for "pass")
    - `suggestions`: list of strings with actionable improvements (may be empty)

    Reply with ONLY the JSON object, nothing else.
    """
    |> String.trim()
  end

  @doc """
  Parse a raw verdict JSON string into a structured result map.

  Returns `{:ok, result}` or `{:error, :invalid_response}`.
  """
  @spec parse_result(String.t()) :: {:ok, result()} | {:error, :invalid_response}
  def parse_result(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    with {:ok, decoded} <- Jason.decode(trimmed),
         {:ok, verdict} <- parse_verdict(Map.get(decoded, "verdict")),
         {:ok, confidence} <- parse_confidence(Map.get(decoded, "confidence")) do
      result = %{
        verdict: verdict,
        confidence: confidence,
        issues: parse_string_list(Map.get(decoded, "issues", [])),
        suggestions: parse_string_list(Map.get(decoded, "suggestions", []))
      }

      {:ok, result}
    else
      _ -> {:error, :invalid_response}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp do_spawn(user_request, assistant_response, tool_summary, opts) do
    session_id = Map.get(opts, :session_id, generate_id())
    agent_id = generate_id()
    working_dir = Map.get(opts, :working_directory, ".")
    model = Map.get(opts, :model)
    auth = Map.get(opts, :auth) || Auth.from_env()

    prompt = build_prompt(user_request, assistant_response, tool_summary)

    agent_config = %{
      agent_id: agent_id,
      prompt: prompt,
      description: "Verify task completion",
      model: model,
      permission_mode: :bypass_permissions,
      working_directory: working_dir,
      caller: nil,
      parent_context: %{
        options: %{
          auth: auth,
          model: model || "claude-haiku-4-5"
        }
      },
      # Verification is read-only; it never needs to run tools.
      tools: [],
      run_in_background: true,
      agent_type: "verification"
    }

    case DynamicSupervisor.start_child(
           ClaudeCode.Agent.Supervisor,
           {AgentServer, agent_config}
         ) do
      {:ok, pid} ->
        # Monitor so we can publish the result when the agent finishes.
        spawn(fn -> await_and_publish(pid, agent_id, session_id, opts) end)

        Logger.debug(
          "[VerificationAgent] spawned agent_id=#{agent_id} session_id=#{session_id}"
        )

        {:ok, agent_id}

      {:error, reason} ->
        Logger.warning("[VerificationAgent] spawn failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp await_and_publish(_pid, agent_id, session_id, opts) do
    timeout = Map.get(opts, :timeout_ms, @default_timeout_ms)

    receive do
      {:agent_done, raw_result} ->
        case parse_result(raw_result) do
          {:ok, result} ->
            Phoenix.PubSub.broadcast(
              ClaudeCode.PubSub,
              "verification:#{session_id}",
              {:verification_result, agent_id, result}
            )

            Logger.debug(
              "[VerificationAgent] agent_id=#{agent_id} verdict=#{result.verdict} " <>
                "confidence=#{result.confidence}"
            )

          {:error, :invalid_response} ->
            Logger.warning(
              "[VerificationAgent] agent_id=#{agent_id} returned unparseable result: " <>
                inspect(raw_result)
            )
        end

      {:agent_error, reason} ->
        Logger.warning("[VerificationAgent] agent_id=#{agent_id} error: #{inspect(reason)}")
    after
      timeout ->
        Logger.warning("[VerificationAgent] agent_id=#{agent_id} timed out after #{timeout}ms")
    end
  end

  defp parse_verdict("pass"), do: {:ok, :pass}
  defp parse_verdict("partial"), do: {:ok, :partial}
  defp parse_verdict("fail"), do: {:ok, :fail}
  defp parse_verdict(_), do: {:error, :invalid_verdict}

  defp parse_confidence(n) when is_number(n) and n >= 0.0 and n <= 1.0, do: {:ok, n / 1}
  defp parse_confidence(_), do: {:error, :invalid_confidence}

  defp parse_string_list(list) when is_list(list) do
    Enum.filter(list, &is_binary/1)
  end

  defp parse_string_list(_), do: []

  defp generate_id do
    :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
  end
end
