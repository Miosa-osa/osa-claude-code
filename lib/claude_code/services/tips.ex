defmodule ClaudeCode.Services.Tips do
  @moduledoc """
  Tip system for displaying contextual hints to users.

  Provides:
  - A registry of all known tips with relevance predicates and cooldown periods
  - Scheduling logic to select the best tip to show on the spinner
  - History tracking (persist which tips were shown, in which session)
  - Custom tip override support (via settings `spinner_tips_override`)

  ## Tip structure

  Each tip is a map with:
  - `:id` — unique identifier string
  - `:content` — `(context -> String.t())` function or static string
  - `:cooldown_sessions` — minimum number of sessions before re-showing
  - `:is_relevant` — `(context -> boolean())` predicate

  ## Selection algorithm

  Among all relevant tips that have passed their cooldown, the tip that has
  been waiting the longest (most sessions since last shown) is chosen.

  ## History

  Tip show history is persisted via a configurable `:tip_history_fn`/
  `:record_tip_fn` pair in application config (defaults to in-process ETS).

  Ported from: src/services/tips/tipRegistry.ts, tipScheduler.ts,
               tipHistory.ts (4 files)
  """

  require Logger

  alias ClaudeCode.Services.Analytics

  # ── Types ─────────────────────────────────────────────────────────────────

  @type tip_context :: %{
          optional(:theme) => String.t(),
          optional(:bash_tools) => MapSet.t(),
          optional(:read_file_state) => map(),
          optional(:num_startups) => non_neg_integer(),
          optional(:platform) => :macos | :linux | :windows | :wsl
        }

  @type tip :: %{
          required(:id) => String.t(),
          required(:content) => String.t() | (tip_context() -> String.t()),
          required(:cooldown_sessions) => non_neg_integer(),
          required(:is_relevant) => (tip_context() | nil -> boolean())
        }

  # ── Built-in tip registry ────────────────────────────────────────────────

  defp builtin_tips do
    [
      %{
        id: "new-user-warmup",
        content: "Start with small features or bug fixes, tell Claude to propose a plan, and verify its suggested edits",
        cooldown_sessions: 3,
        is_relevant: fn ctx ->
          num_startups = (ctx || %{})[:num_startups] || 0
          num_startups < 10
        end
      },
      %{
        id: "git-worktrees",
        content: "Use git worktrees to run multiple Claude sessions in parallel.",
        cooldown_sessions: 10,
        is_relevant: fn ctx ->
          num_startups = (ctx || %{})[:num_startups] || 0
          num_startups > 50
        end
      },
      %{
        id: "custom-commands",
        content: "Create skills by adding .md files to .claude/skills/ in your project or ~/.claude/skills/ for global skills",
        cooldown_sessions: 15,
        is_relevant: fn ctx ->
          num_startups = (ctx || %{})[:num_startups] || 0
          num_startups > 10
        end
      },
      %{
        id: "memory-command",
        content: "Use /memory to view and manage Claude memory",
        cooldown_sessions: 15,
        is_relevant: fn _ctx -> true end
      },
      %{
        id: "permissions",
        content: "Use /permissions to pre-approve and pre-deny bash, edit, and MCP tools",
        cooldown_sessions: 10,
        is_relevant: fn ctx ->
          num_startups = (ctx || %{})[:num_startups] || 0
          num_startups > 10
        end
      },
      %{
        id: "continue",
        content: "Run claude --continue or claude --resume to resume a conversation",
        cooldown_sessions: 10,
        is_relevant: fn _ctx -> true end
      },
      %{
        id: "todo-list",
        content: "Ask Claude to create a todo list when working on complex tasks to track progress",
        cooldown_sessions: 20,
        is_relevant: fn _ctx -> true end
      },
      %{
        id: "custom-agents",
        content: "Use /agents to optimize specific tasks. E.g. Software Architect, Code Writer, Code Reviewer",
        cooldown_sessions: 15,
        is_relevant: fn ctx ->
          num_startups = (ctx || %{})[:num_startups] || 0
          num_startups > 5
        end
      },
      %{
        id: "plan-mode",
        content: "Use Plan Mode to prepare for a complex request before making changes. Press Shift+Tab twice to enable.",
        cooldown_sessions: 5,
        is_relevant: fn _ctx -> true end
      },
      %{
        id: "feedback-command",
        content: "Use /feedback to help us improve!",
        cooldown_sessions: 15,
        is_relevant: fn ctx ->
          num_startups = (ctx || %{})[:num_startups] || 0
          num_startups > 5
        end
      }
    ]
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Return all built-in tips plus any custom tips from settings.
  """
  @spec all_tips() :: [tip()]
  def all_tips do
    custom = get_custom_tips()

    case get_tips_override() do
      %{exclude_default: true} when custom != [] -> custom
      _ -> builtin_tips() ++ custom
    end
  end

  @doc """
  Return the list of tips relevant in the current context that have also
  passed their cooldown period.
  """
  @spec get_relevant_tips(context :: tip_context() | nil) :: [tip()]
  def get_relevant_tips(context \\ nil) do
    all_tips()
    |> Enum.filter(fn tip ->
      tip.is_relevant.(context) and
        sessions_since_last_shown(tip.id) >= tip.cooldown_sessions
    end)
  end

  @doc """
  Select the tip to show on the spinner.

  Returns the relevant tip that has been waiting the longest, or `nil` if
  tips are disabled or none are relevant.
  """
  @spec get_tip_to_show(context :: tip_context() | nil) :: tip() | nil
  def get_tip_to_show(context \\ nil) do
    unless tips_enabled?() do
      nil
    else
      relevant = get_relevant_tips(context)
      select_tip_with_longest_wait(relevant)
    end
  end

  @doc """
  Record that a tip was shown and log the analytics event.
  """
  @spec record_tip_shown(tip :: tip()) :: :ok
  def record_tip_shown(%{id: id, cooldown_sessions: cooldown}) do
    record_tip_shown_in_history(id)

    Analytics.log_event("tengu_tip_shown", %{
      cooldown_sessions: cooldown
    })

    :ok
  end

  @doc """
  Return the number of sessions since a tip was last shown.
  Returns `Infinity` (represented as `:infinity`) if never shown.
  """
  @spec sessions_since_last_shown(tip_id :: String.t()) :: non_neg_integer() | :infinity
  def sessions_since_last_shown(tip_id) do
    case tip_history_fn().(tip_id) do
      nil -> :infinity
      last_session -> current_session_number() - last_session
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp select_tip_with_longest_wait([]), do: nil
  defp select_tip_with_longest_wait([tip]), do: tip

  defp select_tip_with_longest_wait(tips) do
    tips
    |> Enum.map(fn tip ->
      sessions = sessions_since_last_shown(tip.id)
      wait = if sessions == :infinity, do: 999_999, else: sessions
      {wait, tip}
    end)
    |> Enum.max_by(fn {wait, _} -> wait end)
    |> elem(1)
  end

  defp tips_enabled? do
    case Application.get_env(:claude_code, :spinner_tips_enabled) do
      false -> false
      _ -> true
    end
  end

  defp get_custom_tips do
    case get_tips_override() do
      %{tips: tips} when is_list(tips) ->
        tips
        |> Enum.with_index()
        |> Enum.map(fn {content, i} ->
          %{
            id: "custom-tip-#{i}",
            content: content,
            cooldown_sessions: 0,
            is_relevant: fn _ctx -> true end
          }
        end)

      _ ->
        []
    end
  end

  defp get_tips_override do
    Application.get_env(:claude_code, :spinner_tips_override, %{})
  end

  defp tip_history_fn do
    Application.get_env(:claude_code, :tip_history_fn, fn _id -> nil end)
  end

  defp record_tip_shown_in_history(tip_id) do
    case Application.get_env(:claude_code, :record_tip_fn) do
      f when is_function(f, 2) ->
        f.(tip_id, current_session_number())

      _ ->
        :ok
    end
  end

  defp current_session_number do
    Application.get_env(:claude_code, :current_session_number, 0)
  end
end
