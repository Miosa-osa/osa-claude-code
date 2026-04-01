defmodule ClaudeCode.Views.Teams do
  @moduledoc """
  Terminal UI rendering functions for team management — team overview status
  and individual team-member status lines.

  Ported from: src/components/teams/ (2 files)

    * `TeamStatus.tsx`   → `render_team_status/1`
    * `TeamsDialog.tsx`  → `render_team_member/1` (the per-member list rows)

  ## Design notes

  `TeamStatus` in the TypeScript source is a **footer indicator** that shows
  the count of non-lead teammates currently connected in the team context.
  When the count is zero it renders nothing; when selected it shows a hint.

  `TeamsDialog` shows a list of teammates with their permission mode, idle
  state, and an optional detail view for a single teammate.

  Both functions follow the project convention of accepting a single props map
  and returning `[String.t()]`.

  ## Conventions

  * Empty state: `render_team_status/1` returns `[]` when there are no
    teammates (mirrors the `if (totalTeammates === 0) return null` branch).
  * All keys are atoms; optional keys default internally.
  """

  # ── Unicode figures ────────────────────────────────────────────────────────

  @pointer "❯"
  @warning "⚠"
  @ellipsis "…"

  # Permission mode symbols, mirrors permissionModeSymbol() in PermissionMode.ts
  @mode_symbols %{
    default: "",
    plan: "P",
    auto: "A",
    bypass: "!"
  }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Render the team footer status indicator.

  Shows the number of non-lead teammates.  Returns `[]` when the team has
  no non-lead members so the caller can omit the footer row.

  ## Props

    * `:teammates`     – list of teammate maps, each with at least `:name`
    * `:teams_selected` – boolean; invert the badge colour when selected
    * `:show_hint`     – boolean; append "Enter to view" hint when selected

  ## Examples

      iex> ClaudeCode.Views.Teams.render_team_status(%{
      ...>   teammates: [%{name: "alice"}, %{name: "team-lead"}],
      ...>   teams_selected: false,
      ...>   show_hint: false
      ...> })
      ["1 teammate"]

      iex> ClaudeCode.Views.Teams.render_team_status(%{teammates: []})
      []

  Returns a single-element list or `[]`.
  """
  @spec render_team_status(map()) :: [String.t()]
  def render_team_status(props) do
    teammates = Map.get(props, :teammates, [])
    teams_selected = Map.get(props, :teams_selected, false)
    show_hint = Map.get(props, :show_hint, false)

    # Exclude the team-lead from the displayed count, matching the TypeScript
    # filter: `t.name !== 'team-lead'`
    non_leads = Enum.reject(teammates, fn t -> Map.get(t, :name) == "team-lead" end)
    total = length(non_leads)

    if total == 0 do
      []
    else
      label = if total == 1, do: "1 teammate", else: "#{total} teammates"

      status_text =
        if teams_selected do
          "[#{label}]"   # inverse/highlighted representation
        else
          label
        end

      hint_text =
        if show_hint and teams_selected do
          " · Enter to view"
        else
          ""
        end

      ["#{status_text}#{hint_text}"]
    end
  end

  @doc """
  Render a single team member's status row.

  Used in the teammate list inside `TeamsDialog`.  Each row shows a selection
  pointer (if highlighted), the teammate's name, permission mode symbol,
  idle/approval/shutdown state, and the current activity string.

  ## Props

    * `:member`           – teammate status map, containing any of:
      - `:name`           – binary display name
      - `:permission_mode` – atom, one of `:default | :plan | :auto | :bypass`
      - `:is_idle`        – boolean
      - `:awaiting_plan_approval` – boolean
      - `:shutdown_requested`     – boolean
      - `:activity`       – optional binary description of current work
      - `:color`          – optional binary colour name for the name label
    * `:is_selected`      – boolean; prefix with `❯` when `true`
    * `:is_viewed`        – boolean; bold the name when `true` (in this
                            plain-text version we append `*`)
    * `:max_activity_width` – integer cap for the activity column (default 40)

  Returns a single-element list.
  """
  @spec render_team_member(map()) :: [String.t()]
  def render_team_member(props) do
    member = Map.get(props, :member, %{})
    is_selected = Map.get(props, :is_selected, false)
    is_viewed = Map.get(props, :is_viewed, false)
    max_activity_width = Map.get(props, :max_activity_width, 40)

    name = Map.get(member, :name, "teammate")
    permission_mode = Map.get(member, :permission_mode, :default)
    is_idle = Map.get(member, :is_idle, false)
    awaiting_approval = Map.get(member, :awaiting_plan_approval, false)
    shutdown_requested = Map.get(member, :shutdown_requested, false)
    activity = Map.get(member, :activity)

    prefix = if is_selected, do: "#{@pointer} ", else: "  "
    bold_mark = if is_viewed, do: "*", else: ""

    mode_sym = Map.get(@mode_symbols, permission_mode, "")
    mode_part = if mode_sym != "", do: " [#{mode_sym}]", else: ""

    state_icon =
      cond do
        shutdown_requested -> " #{@warning}"
        awaiting_approval  -> " ?"
        is_idle            -> " #{@ellipsis}"
        true               -> ""
      end

    activity_part =
      case activity do
        nil -> ""
        "" -> ""
        text -> "  #{truncate_text(text, max_activity_width)}"
      end

    "#{prefix}#{bold_mark}#{name}#{bold_mark}#{mode_part}#{state_icon}#{activity_part}"
    |> then(&[&1])
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Truncate a string to `max` bytes, appending "…" if cut.
  defp truncate_text(nil, _max), do: ""
  defp truncate_text(text, max) when byte_size(text) <= max, do: text
  defp truncate_text(text, max) do
    String.slice(text, 0, max - 1) <> @ellipsis
  end
end
