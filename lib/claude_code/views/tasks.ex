defmodule ClaudeCode.Views.Tasks do
  @moduledoc """
  Terminal UI rendering functions for background task lists, task status
  lines, streaming output, and compact task pills.

  Ported from: src/components/tasks/ (12 files)

  Each function takes a plain map of props and returns `[String.t()]` — a
  list of rendered lines suitable for terminal output.  The output layer
  handles newline joining and ANSI colour application.

  ## Task types

  The task type discriminant (`:type` key) drives which rendering branch
  executes.  Valid values and their display behaviour:

  | `:type`               | Display                                                    |
  |-----------------------|------------------------------------------------------------|
  | `:local_bash`         | command/description + shell progress badge                 |
  | `:local_agent`        | description + task status badge                           |
  | `:remote_agent`       | `◇/◆` diamond + title + remote progress                  |
  | `:in_process_teammate`| `@name: activity` with teammate colour                    |
  | `:local_workflow`     | workflow name + agent count / status badge                |
  | `:monitor_mcp`        | tool name + status badge                                   |
  | `:dream`              | "dreaming" label                                           |

  ## Conventions

  All render functions accept a single props map.  Keys are atoms.  Optional
  keys default to sensible values internally.
  """

  # ── Unicode figures ────────────────────────────────────────────────────────

  @pointer "❯"
  @diamond_open "◇"
  @diamond_filled "◆"

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Render a list of background tasks, one line per task.

  ## Props

    * `:tasks`          – list of task state maps
    * `:selected_index` – integer index of highlighted row (-1 for none)
    * `:max_activity_width` – integer max chars for the activity column (default 40)
    * `:title`          – optional binary heading line

  Returns a list of rendered lines.
  """
  @spec render_task_list(map()) :: [String.t()]
  def render_task_list(props) do
    tasks = Map.get(props, :tasks, [])
    selected_index = Map.get(props, :selected_index, -1)
    max_activity_width = Map.get(props, :max_activity_width, 40)
    title = Map.get(props, :title)

    heading = if title, do: [title, ""], else: []

    rows =
      tasks
      |> Enum.with_index()
      |> Enum.map(fn {task, idx} ->
        is_selected = idx == selected_index
        prefix = if is_selected, do: "#{@pointer} ", else: "  "
        task_line = render_task_inline(task, max_activity_width)
        "#{prefix}#{task_line}"
      end)

    heading ++ rows
  end

  @doc """
  Render the status badge and description for a single task.

  ## Props

  Accepts a task state map directly, plus the following optional overrides:

    * `:max_activity_width` – integer cap for the activity/description column
    * `:show_type_label`    – boolean; prefix with task type when `true`

  This is the single-task counterpart of `render_task_list/1`.  Returns a
  single-element list.
  """
  @spec render_task_status(map()) :: [String.t()]
  def render_task_status(props) do
    max_activity_width = Map.get(props, :max_activity_width, 40)
    show_type_label = Map.get(props, :show_type_label, false)

    line = render_task_inline(props, max_activity_width)

    if show_type_label do
      type_label = props |> Map.get(:type, :unknown) |> task_type_label()
      ["#{type_label}: #{line}"]
    else
      [line]
    end
  end

  @doc """
  Render streaming output lines from a running task.

  ## Props

    * `:lines`        – list of binary output lines
    * `:task_type`    – task type atom, shown in the header
    * `:description`  – binary task description for the header
    * `:status`       – task status atom
    * `:max_lines`    – integer cap on visible output lines (default 20)

  Returns the header followed by up to `:max_lines` indented output lines.
  """
  @spec render_task_output(map()) :: [String.t()]
  def render_task_output(props) do
    lines = Map.get(props, :lines, [])
    task_type = Map.get(props, :task_type, :unknown)
    description = Map.get(props, :description, "")
    status = Map.get(props, :status, :running)
    max_lines = Map.get(props, :max_lines, 20)

    type_label = task_type_label(task_type)
    status_badge = status_badge_text(status)
    header = "#{type_label}  #{description}  #{status_badge}"

    output_lines =
      lines
      |> Enum.take(-max_lines)
      |> Enum.map(&"  #{&1}")

    [header | output_lines]
  end

  @doc """
  Render a compact inline task pill — a single string.

  Used by `BackgroundTaskStatus` to display tasks in the footer pill row.
  Mirrors the per-task rendering logic in `BackgroundTaskStatus.tsx`.

  ## Props

    * `:task`         – task state map
    * `:is_selected`  – boolean; apply inverse highlight
    * `:is_viewed`    – boolean; show viewed indicator
    * `:max_width`    – integer max chars for the pill (default 30)

  Returns a single-element list.
  """
  @spec render_task_pill(map()) :: [String.t()]
  def render_task_pill(props) do
    task = Map.get(props, :task, %{})
    is_selected = Map.get(props, :is_selected, false)
    max_width = Map.get(props, :max_width, 30)

    type = Map.get(task, :type, :unknown)
    status = Map.get(task, :status, :pending)

    label = pill_label(task, type)
    truncated = truncate_text(label, max_width)
    highlighted = if is_selected, do: "[#{truncated}]", else: truncated

    diamond = if status in [:completed, :failed, :killed], do: @diamond_filled, else: @diamond_open

    ["#{diamond} #{highlighted}"]
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Render a single task to an inline string without a selection prefix.
  # Dispatches on `:type` to mirror BackgroundTask.tsx switch.
  defp render_task_inline(task, max_activity_width) do
    type = Map.get(task, :type, :unknown)
    do_render_task_inline(type, task, max_activity_width)
  end

  # :local_bash — command/description + shell status badge
  defp do_render_task_inline(:local_bash, task, limit) do
    kind = Map.get(task, :kind)
    activity =
      if kind == :monitor do
        Map.get(task, :description, "")
      else
        Map.get(task, :command, "")
      end

    status = Map.get(task, :status, :pending)
    badge = shell_status_badge(status)
    "#{truncate_text(activity, limit)} #{badge}"
  end

  # :remote_agent — diamond + title + progress
  defp do_render_task_inline(:remote_agent, task, limit) do
    status = Map.get(task, :status, :pending)
    is_review = Map.get(task, :is_remote_review, false)
    title = Map.get(task, :title, "")

    if is_review do
      review_progress = Map.get(task, :review_progress, %{})
      format_review_progress(review_progress)
    else
      running = status in [:running, :pending]
      diamond = if running, do: @diamond_open, else: @diamond_filled
      "#{diamond} #{truncate_text(title, limit)}"
    end
  end

  # :local_agent — description + task status badge
  defp do_render_task_inline(:local_agent, task, limit) do
    description = Map.get(task, :description, "")
    status = Map.get(task, :status, :pending)
    notified = Map.get(task, :notified, true)

    label = if status == :completed, do: "done", else: nil
    suffix = if status == :completed and not notified, do: ", unread", else: nil

    badge = task_status_badge_text(status, label: label, suffix: suffix)
    "#{truncate_text(description, limit)} #{badge}"
  end

  # :in_process_teammate — @name: activity
  defp do_render_task_inline(:in_process_teammate, task, limit) do
    identity = Map.get(task, :identity, %{})
    agent_name = Map.get(identity, :agent_name, "teammate")
    activity = describe_teammate_activity(task)

    "@#{agent_name}: #{truncate_text(activity, limit)}"
  end

  # :local_workflow — name + agent count badge
  defp do_render_task_inline(:local_workflow, task, limit) do
    name = Map.get(task, :workflow_name) || Map.get(task, :summary) || Map.get(task, :description, "")
    status = Map.get(task, :status, :pending)
    agent_count = Map.get(task, :agent_count, 0)
    notified = Map.get(task, :notified, true)

    label =
      cond do
        status == :running -> "#{agent_count} #{if agent_count == 1, do: "agent", else: "agents"}"
        status == :completed -> "done"
        true -> nil
      end

    suffix = if status == :completed and not notified, do: ", unread", else: nil

    badge = task_status_badge_text(status, label: label, suffix: suffix)
    "#{truncate_text(name, limit)} #{badge}"
  end

  # :monitor_mcp — tool name + status
  defp do_render_task_inline(:monitor_mcp, task, limit) do
    tool_name = Map.get(task, :tool_name, Map.get(task, :description, "monitor"))
    status = Map.get(task, :status, :pending)
    badge = task_status_badge_text(status)
    "#{truncate_text(tool_name, limit)} #{badge}"
  end

  # :dream — simple "dreaming" label
  defp do_render_task_inline(:dream, _task, _limit) do
    "dreaming"
  end

  # fallback
  defp do_render_task_inline(_type, task, limit) do
    description = Map.get(task, :description, "background task")
    status = Map.get(task, :status, :pending)
    badge = task_status_badge_text(status)
    "#{truncate_text(description, limit)} #{badge}"
  end

  # Derive a human-readable activity string for an in-process teammate.
  # Mirrors `describeTeammateActivity` in taskStatusUtils.tsx.
  defp describe_teammate_activity(task) do
    cond do
      Map.get(task, :shutdown_requested, false) -> "stopping"
      Map.get(task, :awaiting_plan_approval, false) -> "awaiting approval"
      Map.get(task, :is_idle, false) -> "idle"
      true ->
        progress = Map.get(task, :progress, %{})
        recent = Map.get(progress, :recent_activities, [])
        last_activity = Map.get(progress, :last_activity, %{})
        last_desc = Map.get(last_activity, :activity_description)

        summarize_recent_activities(recent) || last_desc || "working"
    end
  end

  # Summarise recent tool activities into a short string.
  # Mirrors `summarizeRecentActivities` heuristic.
  defp summarize_recent_activities([]), do: nil
  defp summarize_recent_activities(activities) do
    activities
    |> Enum.take(-3)
    |> Enum.map_join(", ", fn a -> Map.get(a, :tool_name, "tool") end)
    |> then(fn s -> if s == "", do: nil, else: s end)
  end

  # Format a review progress map as a counts string.
  # Mirrors `formatReviewStageCounts` in RemoteSessionProgress.tsx.
  defp format_review_progress(review_progress) do
    stage = Map.get(review_progress, :stage)
    found = Map.get(review_progress, :found_count, 0)
    verified = Map.get(review_progress, :verified_count, 0)
    refuted = Map.get(review_progress, :refuted_count, 0)

    case stage do
      :synthesizing ->
        parts = ["#{verified} verified"]
        parts = if refuted > 0, do: parts ++ ["#{refuted} refuted"], else: parts
        Enum.join(parts ++ ["deduping"], " · ")

      :verifying ->
        parts = ["#{found} found", "#{verified} verified"]
        parts = if refuted > 0, do: parts ++ ["#{refuted} refuted"], else: parts
        Enum.join(parts, " · ")

      :finding ->
        if found > 0, do: "#{found} found", else: "finding"

      _ ->
        "#{found} found · #{verified} verified"
    end
  end

  # Badge text for a shell (local_bash) task status.
  # Mirrors `ShellProgress` in ShellProgress.tsx.
  defp shell_status_badge(status) do
    case status do
      :completed -> task_status_badge_text(:completed, label: "done")
      :failed    -> task_status_badge_text(:failed, label: "error")
      :killed    -> task_status_badge_text(:killed, label: "stopped")
      _          -> task_status_badge_text(:running)
    end
  end

  # Generic badge — mirrors `TaskStatusText` in ShellProgress.tsx.
  # Returns "(label)" with a colour hint comment.
  defp task_status_badge_text(status, opts \\ []) do
    label = Keyword.get(opts, :label) || to_string(status)
    suffix = Keyword.get(opts, :suffix, "")

    # Colour hint embedded in brackets so the output layer can parse it:
    # success → green, error → red, warning → yellow, else → dim
    color_tag =
      case status do
        :completed -> "success"
        :failed    -> "error"
        :killed    -> "warning"
        _          -> "dim"
      end

    "(#{label}#{suffix})"
    # NOTE: The output layer uses `color_tag` via a separate styling pass.
    # We return only the printable text here for simplicity.
    _ = color_tag
    "(#{label}#{suffix})"
  end

  defp status_badge_text(status) do
    task_status_badge_text(status)
  end

  # Short display label for a task type atom.
  defp task_type_label(type) do
    case type do
      :local_bash            -> "shell"
      :local_agent           -> "agent"
      :remote_agent          -> "cloud"
      :in_process_teammate   -> "teammate"
      :local_workflow        -> "workflow"
      :monitor_mcp           -> "monitor"
      :dream                 -> "dream"
      _                      -> "task"
    end
  end

  # Compact one-word label for the footer pill.
  defp pill_label(task, type) do
    case type do
      :local_bash ->
        kind = Map.get(task, :kind)
        if kind == :monitor, do: "monitor", else: "shell"

      :local_agent ->
        Map.get(task, :description, "agent")
        |> truncate_text(20)

      :remote_agent ->
        title = Map.get(task, :title, "cloud")
        truncate_text(title, 20)

      :in_process_teammate ->
        identity = Map.get(task, :identity, %{})
        Map.get(identity, :agent_name, "teammate")

      :local_workflow ->
        Map.get(task, :workflow_name) || Map.get(task, :summary) || "workflow"
        |> truncate_text(20)

      :monitor_mcp ->
        Map.get(task, :tool_name, "monitor")

      :dream ->
        "dreaming"

      _ ->
        Map.get(task, :description, "task") |> truncate_text(20)
    end
  end

  # Truncate text to `max` bytes, appending "…" if cut.
  defp truncate_text(nil, _max), do: ""
  defp truncate_text(text, max) when byte_size(text) <= max, do: text
  defp truncate_text(text, max) do
    String.slice(text, 0, max - 1) <> "…"
  end
end
