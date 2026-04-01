defmodule ClaudeCode.Tasks.PillLabel do
  @moduledoc """
  Compact footer-pill label for a set of background tasks.

  Ported from: src/tasks/pillLabel.ts

  Used by both the footer pill component and the turn-duration transcript line
  so both surfaces agree on terminology.
  """

  alias ClaudeCode.Tasks.Types

  # Unicode diamond characters matching figures.ts constants.
  @diamond_filled "◆"
  @diamond_open "◇"

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Produces the compact label string for the given list of background tasks.

  Mirrors `getPillLabel` in `src/tasks/pillLabel.ts`.
  """
  @spec get_pill_label([Types.background_task_state()]) :: String.t()
  def get_pill_label([]), do: ""

  def get_pill_label(tasks) do
    n = length(tasks)
    all_same_type = Enum.all?(tasks, &(&1.type == hd(tasks).type))

    if all_same_type do
      label_for_homogeneous(hd(tasks).type, tasks, n)
    else
      "#{n} background #{if n == 1, do: "task", else: "tasks"}"
    end
  end

  @doc """
  Returns `true` when the pill should show the dimmed " · ↓ to view" CTA.

  Only the two ultraplan attention states (`needs_input`, `plan_ready`) surface
  the CTA; plain running shows just the diamond + label.

  Mirrors `pillNeedsCta` in `src/tasks/pillLabel.ts`.
  """
  @spec pill_needs_cta([Types.background_task_state()]) :: boolean()
  def pill_needs_cta([%{type: :remote_agent, is_ultraplan: true, ultraplan_phase: phase}])
      when not is_nil(phase),
      do: true

  def pill_needs_cta(_), do: false

  # ── Homogeneous label helpers ──────────────────────────────────────────────

  defp label_for_homogeneous(:local_bash, tasks, n) do
    monitors = Enum.count(tasks, &(Map.get(&1, :kind) == :monitor))
    shells = n - monitors
    parts = []
    parts = if shells > 0, do: parts ++ [if(shells == 1, do: "1 shell", else: "#{shells} shells")], else: parts
    parts = if monitors > 0, do: parts ++ [if(monitors == 1, do: "1 monitor", else: "#{monitors} monitors")], else: parts
    Enum.join(parts, ", ")
  end

  defp label_for_homogeneous(:in_process_teammate, tasks, _n) do
    team_count =
      tasks
      |> Enum.map(&get_in(&1, [:identity, :team_name]))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> length()

    if team_count == 1, do: "1 team", else: "#{team_count} teams"
  end

  defp label_for_homogeneous(:local_agent, _tasks, n) do
    if n == 1, do: "1 local agent", else: "#{n} local agents"
  end

  defp label_for_homogeneous(:remote_agent, tasks, n) do
    first = hd(tasks)

    if n == 1 and Map.get(first, :is_ultraplan) do
      case Map.get(first, :ultraplan_phase) do
        :plan_ready -> "#{@diamond_filled} ultraplan ready"
        :needs_input -> "#{@diamond_open} ultraplan needs your input"
        _ -> "#{@diamond_open} ultraplan"
      end
    else
      if n == 1,
        do: "#{@diamond_open} 1 cloud session",
        else: "#{@diamond_open} #{n} cloud sessions"
    end
  end

  defp label_for_homogeneous(:local_workflow, _tasks, n) do
    if n == 1, do: "1 background workflow", else: "#{n} background workflows"
  end

  defp label_for_homogeneous(:monitor_mcp, _tasks, n) do
    if n == 1, do: "1 monitor", else: "#{n} monitors"
  end

  defp label_for_homogeneous(:dream, _tasks, _n), do: "dreaming"

  defp label_for_homogeneous(_type, _tasks, n) do
    "#{n} background #{if n == 1, do: "task", else: "tasks"}"
  end
end
