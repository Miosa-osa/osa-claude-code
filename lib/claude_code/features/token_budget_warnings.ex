defmodule ClaudeCode.Features.TokenBudgetWarnings do
  @moduledoc """
  Proactive token budget warnings and compaction trigger.

  Implements the `TOKEN_BUDGET` and `COMPACTION_REMINDERS` feature flags.
  Wires into `ClaudeCode.Utils.TokenBudget` to monitor context-window usage
  and inject reminders or trigger compaction when approaching limits.

  ## How it works

  After each API response, call `check_and_inject/4`.  If the current token
  usage crosses a configured threshold the function returns one of:

  - `{:ok, nil}` — no action needed
  - `{:ok, reminder_text}` — inject this text as a system reminder into the
    next user message (or surface it in the UI)
  - `{:compact, reminder_text}` — trigger compaction immediately after
    surfacing the reminder

  The thresholds mirror the TypeScript `TOKEN_BUDGET` implementation:
  - **warning** (75% of effective window): inject a gentle reminder
  - **error** (90% of effective window): inject a stronger reminder
  - **autocompact** (above the compaction threshold): return `:compact`

  ## Compaction reminders

  When `COMPACTION_REMINDERS` is also enabled, the reminder text includes
  explicit instructions to Claude reminding it to conserve context and
  suggesting `/compact` to the user.

  ## Integration

  Call `check_and_inject/4` from the query engine immediately after receiving
  an API response that carries token usage metadata:

      case TokenBudgetWarnings.check_and_inject(messages, model, usage, opts) do
        {:ok, nil} -> continue_normally()
        {:ok, text} -> inject_system_reminder(text)
        {:compact, text} -> trigger_compaction(text)
      end
  """

  alias ClaudeCode.Features.Flags
  alias ClaudeCode.Utils.TokenBudget

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type inject_result ::
          {:ok, nil}
          | {:ok, String.t()}
          | {:compact, String.t()}

  @type check_opts :: %{
          optional(:auto_compact_enabled) => boolean(),
          optional(:compaction_reminders) => boolean()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Check current token usage and return the appropriate action.

  Returns `{:ok, nil}` (no action), `{:ok, reminder}` (inject text), or
  `{:compact, reminder}` (trigger compaction).

  Both the `token_budget` and `compaction_reminders` flags are checked
  separately — budget checking can be on while compaction reminders are off.

  ## Parameters

  - `messages` — current conversation message list
  - `model` — model string (used to look up context window size)
  - `api_token_count` — precise token count from the last API response, or nil
    to use the message-based estimate
  - `opts` — `check_opts` map

  ## Guard

  Returns `{:ok, nil}` immediately when the `token_budget` flag is disabled.
  """
  @spec check_and_inject(list(), String.t(), non_neg_integer() | nil, check_opts()) ::
          inject_result()
  def check_and_inject(messages, model, api_token_count \\ nil, opts \\ %{}) do
    if not Flags.enabled?(:token_budget) do
      {:ok, nil}
    else
      auto_compact_enabled = Map.get(opts, :auto_compact_enabled, true)
      compaction_reminders = Flags.enabled?(:compaction_reminders) and Map.get(opts, :compaction_reminders, true)

      token_count =
        if api_token_count do
          api_token_count
        else
          TokenBudget.estimate_messages_tokens(messages)
        end

      state = TokenBudget.token_warning_state(token_count, model, auto_compact_enabled)

      cond do
        state.above_autocompact_threshold ->
          text = compact_trigger_text(compaction_reminders)
          Logger.debug("[TokenBudgetWarnings] autocompact threshold reached at #{token_count} tokens")
          {:compact, text}

        state.above_error_threshold ->
          text = error_reminder_text(state.percent_left, compaction_reminders)
          Logger.debug("[TokenBudgetWarnings] error threshold reached at #{token_count} tokens (#{state.percent_left}% left)")
          {:ok, text}

        state.above_warning_threshold ->
          text = warning_reminder_text(state.percent_left, compaction_reminders)
          Logger.debug("[TokenBudgetWarnings] warning threshold reached at #{token_count} tokens (#{state.percent_left}% left)")
          {:ok, text}

        true ->
          {:ok, nil}
      end
    end
  end

  @doc """
  Returns true if the current token count is at the hard blocking limit.

  When `at_blocking_limit` is true the query engine should refuse to accept
  new user messages until compaction has occurred.
  """
  @spec at_blocking_limit?(list(), String.t(), non_neg_integer() | nil) :: boolean()
  def at_blocking_limit?(messages, model, api_token_count \\ nil) do
    if not Flags.enabled?(:token_budget) do
      false
    else
      token_count =
        if api_token_count do
          api_token_count
        else
          TokenBudget.estimate_messages_tokens(messages)
        end

      state = TokenBudget.token_warning_state(token_count, model)
      state.at_blocking_limit
    end
  end

  @doc """
  Compute the percentage of context window remaining, or nil when the flag is off.
  """
  @spec percent_remaining(list(), String.t(), non_neg_integer() | nil) :: non_neg_integer() | nil
  def percent_remaining(messages, model, api_token_count \\ nil) do
    if not Flags.enabled?(:token_budget) do
      nil
    else
      token_count =
        if api_token_count do
          api_token_count
        else
          TokenBudget.estimate_messages_tokens(messages)
        end

      state = TokenBudget.token_warning_state(token_count, model)
      state.percent_left
    end
  end

  # ---------------------------------------------------------------------------
  # Private: reminder text builders
  # ---------------------------------------------------------------------------

  defp warning_reminder_text(percent_left, compaction_reminders) do
    base = "<system>Warning: You have #{percent_left}% of your context window remaining.</system>"

    if compaction_reminders do
      base <>
        " <system>To free context, the user can type /compact. Consider concluding your current task soon.</system>"
    else
      base
    end
  end

  defp error_reminder_text(percent_left, compaction_reminders) do
    base =
      "<system>IMPORTANT: You only have #{percent_left}% of your context window remaining. " <>
        "Avoid verbose output and unnecessary repetition.</system>"

    if compaction_reminders do
      base <>
        " <system>The user should type /compact now to summarize the conversation and free context. " <>
          "Wrap up any in-progress work before the window fills.</system>"
    else
      base
    end
  end

  defp compact_trigger_text(compaction_reminders) do
    base =
      "<system>CRITICAL: Context window nearly full. Auto-compaction triggered.</system>"

    if compaction_reminders do
      base <>
        " <system>Your conversation history is being summarized to free context. " <>
          "Pending tool calls may be affected.</system>"
    else
      base
    end
  end
end
