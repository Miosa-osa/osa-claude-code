defmodule ClaudeCode.Views.Agents do
  @moduledoc """
  Terminal UI rendering functions for agent status, swarm visualisation,
  agent creation wizard, and compact agent pills.

  Ported from: src/components/agents/ (26 files)

  Each function takes a plain map of props and returns a list of iodata
  lines (strings) ready for emission to the terminal.  Callers are
  responsible for joining with newlines and writing to stdout.

  ## Conventions

  * Functions named `render_*/1` accept a single props map and return
    `[String.t()]` — a list of rendered lines (never `nil`).
  * Helper/private functions are prefixed with their domain and kept below
    the public API section.
  * All Unicode symbols are defined as module attributes to keep the
    rendering functions readable.
  * Color/style annotations follow the project convention of returning plain
    strings; actual ANSI escape application is handled by the output layer.
  """

  alias ClaudeCode.Tasks.Types, as: TaskTypes

  # ── Unicode figures (mirrors src/constants/figures.ts) ───────────────────

  @pointer "❯"
  @bullet "•"
  @circle "○"
  @black_circle "●"
  @play_icon "▶"
  @pause_icon "▌▌"
  @tick "✔"
  @cross "✖"
  @warning "⚠"
  @ellipsis "…"

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Render a single agent's status line.

  ## Props

    * `:agent_type`    – binary, the agent's type identifier
    * `:status`        – `:pending | :running | :completed | :failed | :killed`
    * `:description`   – binary, short description shown after the bullet
    * `:is_idle`       – boolean, shows `…` instead of `▶` when `true`
    * `:is_selected`   – boolean, prefix with pointer when `true`
    * `:awaiting_approval` – boolean, show `?` icon when `true`
    * `:has_error`     – boolean, show `✖` icon when `true`
    * `:shutdown_requested` – boolean, show `⚠` icon when `true`
    * `:color`         – optional binary colour name for the agent label

  ## Examples

      iex> ClaudeCode.Views.Agents.render_agent_status(%{
      ...>   agent_type: "code-reviewer",
      ...>   status: :running,
      ...>   description: "reviewing pull request",
      ...>   is_selected: true
      ...> })
      ["❯ ▶ code-reviewer  reviewing pull request"]

  Returns a single-element list containing the rendered line.
  """
  @spec render_agent_status(map()) :: [String.t()]
  def render_agent_status(props) do
    agent_type = Map.get(props, :agent_type, "agent")
    status = Map.get(props, :status, :pending)
    description = Map.get(props, :description, "")
    is_idle = Map.get(props, :is_idle, false)
    is_selected = Map.get(props, :is_selected, false)
    has_error = Map.get(props, :has_error, false)
    awaiting_approval = Map.get(props, :awaiting_approval, false)
    shutdown_requested = Map.get(props, :shutdown_requested, false)

    prefix = if is_selected, do: "#{@pointer} ", else: "  "
    icon = status_icon(status, is_idle: is_idle, has_error: has_error,
                        awaiting_approval: awaiting_approval,
                        shutdown_requested: shutdown_requested)

    desc_part = if description != "", do: "  #{description}", else: ""

    ["#{prefix}#{icon} #{agent_type}#{desc_part}"]
  end

  @doc """
  Render a list of agents, one line each, with optional creation entry.

  ## Props

    * `:agents`         – list of agent maps (each with `:agent_type`, `:status`, etc.)
    * `:selected_index` – integer index of the highlighted row (0-based)
    * `:show_create_new` – boolean, prepend a "Create new agent" row
    * `:create_new_selected` – boolean, highlight the create-new row
    * `:title`          – optional binary heading rendered above the list

  Returns a list of lines — one per agent plus optional heading and
  create-new row.
  """
  @spec render_agent_list(map()) :: [String.t()]
  def render_agent_list(props) do
    agents = Map.get(props, :agents, [])
    selected_index = Map.get(props, :selected_index, -1)
    show_create_new = Map.get(props, :show_create_new, false)
    create_new_selected = Map.get(props, :create_new_selected, false)
    title = Map.get(props, :title)

    heading = if title, do: [title, ""], else: []

    create_new_row =
      if show_create_new do
        prefix = if create_new_selected, do: "#{@pointer} ", else: "  "
        ["#{prefix}Create new agent"]
      else
        []
      end

    agent_rows =
      agents
      |> Enum.sort_by(&Map.get(&1, :agent_type, ""))
      |> Enum.with_index()
      |> Enum.map(fn {agent, idx} ->
        is_selected = not create_new_selected and idx == selected_index
        agent_type = Map.get(agent, :agent_type, "agent")
        source = Map.get(agent, :source)
        is_built_in = source == "built-in"
        is_overridden = Map.get(agent, :is_overridden, false)
        overridden_by = Map.get(agent, :overridden_by)
        model = Map.get(agent, :model)
        memory = Map.get(agent, :memory)

        prefix = cond do
          is_built_in -> "  "
          is_selected -> "#{@pointer} "
          true -> "  "
        end

        model_part = if model && model != "", do: " · #{model}", else: ""
        memory_part = if memory && memory != "", do: " · #{memory} memory", else: ""

        shadow_part =
          if overridden_by do
            " #{@warning} shadowed by #{overridden_by}"
          else
            ""
          end

        dim_part = if is_built_in or is_overridden, do: " (dim)", else: ""

        "#{prefix}#{agent_type}#{model_part}#{memory_part}#{shadow_part}#{dim_part}"
      end)

    heading ++ create_new_row ++ agent_rows
  end

  @doc """
  Render a multi-agent swarm visualisation.

  Shows the main session line at the top followed by one line per agent task,
  with elapsed time, token count, and current activity.  Mirrors the
  `CoordinatorTaskPanel` component.

  ## Props

    * `:agents`               – list of agent task maps.  Each map may contain:
      - `:id`                 – task ID string
      - `:name`               – optional display name string
      - `:status`             – task status atom
      - `:description`        – binary activity description
      - `:start_time`         – integer milliseconds since epoch
      - `:end_time`           – optional integer
      - `:progress`           – optional map with `:token_count`, `:last_activity`, `:summary`
      - `:pending_messages`   – list of queued messages
    * `:viewing_agent_task_id` – optional binary ID of the agent currently in foreground view
    * `:selected_index`       – integer; 0 = main line, 1+ = agent lines
    * `:is_leader_idle`       – boolean; show `…` on the main line when idle

  Returns a list of lines — the main line followed by one line per agent.
  """
  @spec render_swarm_overview(map()) :: [String.t()]
  def render_swarm_overview(props) do
    agents = Map.get(props, :agents, [])
    viewing_id = Map.get(props, :viewing_agent_task_id)
    selected_index = Map.get(props, :selected_index, -1)
    is_leader_idle = Map.get(props, :is_leader_idle, false)

    main_line = render_swarm_main_line(%{
      is_selected: selected_index == 0,
      is_viewed: viewing_id == nil,
      is_idle: is_leader_idle
    })

    agent_lines =
      agents
      |> Enum.with_index(1)
      |> Enum.map(fn {task, idx} ->
        render_swarm_agent_line(%{
          task: task,
          is_selected: selected_index == idx,
          is_viewed: viewing_id == Map.get(task, :id)
        })
      end)

    [main_line | agent_lines]
  end

  @doc """
  Render streaming output lines for a running agent.

  ## Props

    * `:lines`        – list of binary output lines to display
    * `:agent_type`   – binary agent type identifier shown in the header
    * `:status`       – task status atom
    * `:max_lines`    – integer cap on visible lines (default 20)

  Returns the header line followed by up to `:max_lines` output lines.
  """
  @spec render_agent_output(map()) :: [String.t()]
  def render_agent_output(props) do
    lines = Map.get(props, :lines, [])
    agent_type = Map.get(props, :agent_type, "agent")
    status = Map.get(props, :status, :running)
    max_lines = Map.get(props, :max_lines, 20)

    icon = status_icon(status)
    header = "#{icon} #{agent_type}"

    visible_lines =
      lines
      |> Enum.take(-max_lines)
      |> Enum.map(&"  #{&1}")

    [header | visible_lines]
  end

  @doc """
  Render the new-agent creation wizard state.

  The wizard progresses through a fixed ordered sequence of steps.  Each call
  renders the current step indicator and any step-specific content lines.

  ## Props

    * `:current_step`  – atom naming the active step, one of:
        `:location | :method | :generate | :type | :prompt | :description |
         :tools | :model | :color | :memory | :confirm`
    * `:total_steps`   – integer total step count (default 10)
    * `:title`         – optional binary override for the wizard title
    * `:step_content`  – list of binary lines for the step body (optional)
    * `:errors`        – list of binary validation error strings
    * `:warnings`      – list of binary warning strings

  Returns header lines, step indicator, step-content lines, and any
  error/warning lines.
  """
  @spec render_new_agent_wizard(map()) :: [String.t()]
  def render_new_agent_wizard(props) do
    current_step = Map.get(props, :current_step, :location)
    total_steps = Map.get(props, :total_steps, 10)
    title = Map.get(props, :title, "Create new agent")
    step_content = Map.get(props, :step_content, [])
    errors = Map.get(props, :errors, [])
    warnings = Map.get(props, :warnings, [])

    step_number = wizard_step_number(current_step)
    step_label = wizard_step_label(current_step)

    header = [
      title,
      "Step #{step_number}/#{total_steps}: #{step_label}",
      ""
    ]

    error_lines = Enum.map(errors, &"#{@cross} #{&1}")
    warning_lines = Enum.map(warnings, &"#{@warning} #{&1}")

    header ++ step_content ++ error_lines ++ warning_lines
  end

  @doc """
  Render a compact agent status pill — a single inline string.

  Used in the footer pill row to represent one agent in minimal horizontal
  space.  Mirrors the pill rendering in `BackgroundTaskStatus.tsx`.

  ## Props

    * `:agent_type`   – binary agent type name
    * `:status`       – task status atom
    * `:color`        – optional binary colour name
    * `:is_selected`  – boolean; apply inverse highlighting
    * `:is_idle`      – boolean; show idle icon
    * `:is_viewed`    – boolean; show filled bullet when this agent is in view

  Returns a single-element list containing the inline pill string.
  """
  @spec render_agent_pill(map()) :: [String.t()]
  def render_agent_pill(props) do
    agent_type = Map.get(props, :agent_type, "agent")
    status = Map.get(props, :status, :pending)
    is_selected = Map.get(props, :is_selected, false)
    is_idle = Map.get(props, :is_idle, false)
    is_viewed = Map.get(props, :is_viewed, false)

    bullet = if is_viewed, do: @black_circle, else: @circle
    icon = status_icon(status, is_idle: is_idle)
    highlight = if is_selected, do: "[#{agent_type}]", else: agent_type

    ["#{bullet} #{icon} #{highlight}"]
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Renders the "main" row of the swarm panel (the leader session).
  defp render_swarm_main_line(props) do
    is_selected = Map.get(props, :is_selected, false)
    is_viewed = Map.get(props, :is_viewed, true)
    is_idle = Map.get(props, :is_idle, false)

    prefix = if is_selected, do: "#{@pointer} ", else: "  "
    bullet = if is_viewed, do: @black_circle, else: @circle
    bold_marker = if is_viewed, do: "*", else: ""
    icon = if is_idle, do: @ellipsis, else: @play_icon

    "#{prefix}#{bullet} #{bold_marker}main#{bold_marker} #{icon}"
  end

  # Renders a single agent row inside the swarm overview.
  defp render_swarm_agent_line(props) do
    task = Map.get(props, :task, %{})
    is_selected = Map.get(props, :is_selected, false)
    is_viewed = Map.get(props, :is_viewed, false)

    name = Map.get(task, :name)
    status = Map.get(task, :status, :pending)
    description = Map.get(task, :description, "")
    start_time = Map.get(task, :start_time, 0)
    end_time = Map.get(task, :end_time)
    progress = Map.get(task, :progress, %{})
    pending_messages = Map.get(task, :pending_messages, [])

    _is_running = not TaskTypes.is_background_task(%{status: status, is_backgrounded: true}) == false
    is_terminal = status in [:completed, :failed, :killed]

    elapsed_ms =
      cond do
        is_terminal and end_time != nil -> end_time - start_time
        start_time > 0 -> System.system_time(:millisecond) - start_time
        true -> 0
      end

    elapsed = format_duration(max(0, elapsed_ms))

    token_count = Map.get(progress, :token_count)
    last_activity = Map.get(progress, :last_activity)
    summary = Map.get(progress, :summary)

    arrow = if last_activity, do: "↓", else: "↑"

    token_part =
      if token_count != nil and token_count > 0 do
        " · #{arrow} #{format_number(token_count)} tokens"
      else
        ""
      end

    queued_count = length(pending_messages)
    queued_part = if queued_count > 0, do: " · #{queued_count} queued", else: ""

    display_description = summary || description

    sep = if is_terminal, do: @pause_icon, else: @play_icon
    name_part = if name, do: "#{name}: ", else: ""

    prefix = if is_selected, do: "#{@pointer} ", else: "  "
    bullet = if is_viewed, do: @black_circle, else: @circle
    dim = not is_selected and not is_viewed

    suffix = " #{sep} #{elapsed}#{token_part}#{queued_part}"
    desc_truncated = truncate_text(display_description, 60)

    dim_marker = if dim, do: " (dim)", else: ""

    "#{prefix}#{bullet} #{name_part}#{desc_truncated}#{suffix}#{dim_marker}"
  end

  # Returns the appropriate Unicode icon for a task status.
  # Mirrors `getTaskStatusIcon` in taskStatusUtils.tsx.
  defp status_icon(status, opts \\ []) do
    is_idle = Keyword.get(opts, :is_idle, false)
    has_error = Keyword.get(opts, :has_error, false)
    awaiting_approval = Keyword.get(opts, :awaiting_approval, false)
    shutdown_requested = Keyword.get(opts, :shutdown_requested, false)

    cond do
      has_error -> @cross
      awaiting_approval -> "?"
      shutdown_requested -> @warning
      status == :running and is_idle -> @ellipsis
      status == :running -> @play_icon
      status == :completed -> @tick
      status in [:failed, :killed] -> @cross
      true -> @bullet
    end
  end

  # Wizard step ordering mirrors CreateAgentWizard.tsx steps array.
  defp wizard_step_number(step) do
    steps = [:location, :method, :generate, :type, :prompt, :description,
             :tools, :model, :color, :memory, :confirm]
    case Enum.find_index(steps, &(&1 == step)) do
      nil -> 1
      idx -> idx + 1
    end
  end

  # Human-readable label for each wizard step.
  defp wizard_step_label(step) do
    case step do
      :location    -> "Location"
      :method      -> "Method"
      :generate    -> "Generate"
      :type        -> "Type"
      :prompt      -> "System prompt"
      :description -> "Description"
      :tools       -> "Tools"
      :model       -> "Model"
      :color       -> "Color"
      :memory      -> "Memory"
      :confirm     -> "Confirm"
      _            -> "Setup"
    end
  end

  # Truncate a string to at most `max` characters, appending "…" if cut.
  defp truncate_text(nil, _max), do: ""
  defp truncate_text(text, max) when byte_size(text) <= max, do: text
  defp truncate_text(text, max) do
    String.slice(text, 0, max - 1) <> @ellipsis
  end

  # Format milliseconds as "Xs", "Xm Ys", or "Xh Ym".
  defp format_duration(ms) when ms < 1_000, do: "0s"
  defp format_duration(ms) when ms < 60_000 do
    "#{div(ms, 1_000)}s"
  end
  defp format_duration(ms) when ms < 3_600_000 do
    minutes = div(ms, 60_000)
    seconds = div(rem(ms, 60_000), 1_000)
    "#{minutes}m #{seconds}s"
  end
  defp format_duration(ms) do
    hours = div(ms, 3_600_000)
    minutes = div(rem(ms, 3_600_000), 60_000)
    "#{hours}h #{minutes}m"
  end

  # Format a large integer with "k" suffix for thousands.
  defp format_number(n) when n >= 1_000, do: "#{div(n, 1_000)}k"
  defp format_number(n), do: "#{n}"
end
