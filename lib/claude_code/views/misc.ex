defmodule ClaudeCode.Views.Misc do
  @moduledoc """
  Miscellaneous small UI components for Claude Code.

  Ported from: various small TS components including
  `src/components/wizard/`, `src/components/sandbox/`, `src/components/skills/`,
  `src/components/memory/`, `src/components/grove/`, `src/components/feedback/`,
  `src/components/logo/`, `src/components/help/`, `src/components/TrustDialog/`,
  and related utilities.

  Combines components that do not warrant a dedicated module. All functions
  return `TermUI.Component.RenderNode` trees.

  ## Functions

  - `render_wizard_step/1` — single onboarding wizard step
  - `render_sandbox_notice/1` — sandbox mode indicator banner
  - `render_help/1` — help text / keybinding cheatsheet
  - `render_onboarding/1` — first-run onboarding screen
  - `render_doctor_results/1` — system diagnostics output
  - `render_cost_display/1` — token usage and cost summary
  - `render_logo/0` — ASCII Claude Code logo
  """

  use TermUI.Component

  alias TermUI.Component.RenderNode
  alias TermUI.Renderer.Style

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_logo Style.new() |> Style.fg({229, 160, 89}) |> Style.bold()
  @style_header Style.new() |> Style.fg(:bright_white) |> Style.bold()
  @style_subheader Style.new() |> Style.fg(:cyan) |> Style.bold()
  @style_normal Style.new() |> Style.fg(:white)
  @style_muted Style.new() |> Style.fg(:bright_black)
  @style_border Style.new() |> Style.fg(:bright_black)
  @style_key Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_description Style.new() |> Style.fg(:white)
  @style_success Style.new() |> Style.fg(:green)
  @style_warning Style.new() |> Style.fg(:yellow)
  @style_error Style.new() |> Style.fg(:red)
  @style_sandbox Style.new() |> Style.fg(:black) |> Style.bg(:yellow) |> Style.bold()
  @style_cost_label Style.new() |> Style.fg(:bright_black)
  @style_cost_value Style.new() |> Style.fg(:white)
  @style_wizard_step_active Style.new() |> Style.fg(:cyan) |> Style.bold()
  @style_wizard_step_done Style.new() |> Style.fg(:green)
  @style_wizard_step_pending Style.new() |> Style.fg(:bright_black)
  @style_version Style.new() |> Style.fg(:bright_black)

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Renders the Claude Code ASCII logo.

  Returns a `RenderNode` containing the multi-line logo art, styled in the
  characteristic amber/orange colour used in the original TS build.

  ## Example

      render_logo()
  """
  @spec render_logo() :: RenderNode.t()
  def render_logo do
    lines = [
      "   ___  _                 _       ___        _",
      "  / __|| | __ _  _  _  __| | ___ / __| ___  __| | ___",
      " | (__ | |/ _` || || |/ _` |/ -_)\\__ \\/ _ \\/ _` |/ -_)",
      "  \\___||_|\\__,_| \\_,_|\\__,_|\\___|___/\\___/\\__,_|\\___|"
    ]

    nodes = Enum.map(lines, fn line -> text(line, @style_logo) end)
    stack(:vertical, nodes)
  end

  @doc """
  Renders a single step inside an onboarding wizard.

  Accepts a props map with:
  - `:step_number` — integer 1-based step index (required)
  - `:total_steps` — integer total step count (required)
  - `:title` — string step title (required)
  - `:description` — string step body text (default: `nil`)
  - `:status` — `:active` | `:done` | `:pending` (default: `:active`)
  - `:content` — optional child `RenderNode` to embed below description (default: `nil`)

  ## Example

      render_wizard_step(%{
        step_number: 1,
        total_steps: 4,
        title: "Choose your model",
        description: "Select the default model for new conversations.",
        status: :active
      })
  """
  @spec render_wizard_step(map()) :: RenderNode.t()
  def render_wizard_step(props) do
    step_num = Map.fetch!(props, :step_number)
    total = Map.fetch!(props, :total_steps)
    title = Map.fetch!(props, :title)
    description = Map.get(props, :description)
    status = Map.get(props, :status, :active)
    content = Map.get(props, :content)

    {step_style, icon} = wizard_step_style(status)
    counter = "#{step_num}/#{total}"

    header_row =
      stack(:horizontal, [
        text(icon <> " ", step_style),
        text(title, step_style),
        text("  " <> counter, @style_muted)
      ])

    desc_node =
      if description do
        text("    " <> description, @style_normal)
      else
        empty()
      end

    content_node = content || empty()

    stack(:vertical, [header_row, desc_node, content_node])
  end

  @doc """
  Renders a sandbox mode notice banner.

  Accepts a props map with:
  - `:enabled` — boolean, whether sandbox mode is currently active (required)
  - `:reason` — optional explanation string (default: `nil`)

  When `:enabled` is `false` the banner is omitted (returns `empty()`).

  ## Example

      render_sandbox_notice(%{enabled: true, reason: "Network access blocked"})
  """
  @spec render_sandbox_notice(map()) :: RenderNode.t()
  def render_sandbox_notice(props) do
    enabled = Map.fetch!(props, :enabled)
    reason = Map.get(props, :reason)

    if not enabled do
      empty()
    else
      suffix = if reason, do: "  " <> reason, else: ""

      stack(:horizontal, [
        text(" ⬡ SANDBOX ", @style_sandbox),
        text(suffix, @style_warning)
      ])
    end
  end

  @doc """
  Renders the help / keybindings cheatsheet.

  Accepts a props map with:
  - `:mode` — `:normal` | `:vim` | `:plan` (default: `:normal`)
  - `:width` — render width hint (default: `60`)

  ## Example

      render_help(%{mode: :normal})
  """
  @spec render_help(map()) :: RenderNode.t()
  def render_help(props) do
    mode = Map.get(props, :mode, :normal)
    _width = Map.get(props, :width, 60)

    title = text("Keyboard Shortcuts", @style_header)
    divider = text(String.duplicate("─", 50), @style_border)

    bindings = keybindings(mode)

    rows =
      Enum.flat_map(bindings, fn {section, keys} ->
        section_header = text("  " <> section, @style_subheader)

        key_rows =
          Enum.map(keys, fn {key, desc} ->
            key_str = String.pad_trailing(key, 18)

            stack(:horizontal, [
              text("    " <> key_str, @style_key),
              text(desc, @style_description)
            ])
          end)

        [section_header | key_rows] ++ [text("", Style.new())]
      end)

    stack(:vertical, [title, divider | rows])
  end

  @doc """
  Renders the first-run onboarding screen.

  Accepts a props map with:
  - `:version` — string version (default: `""`)
  - `:current_step` — integer 0-based step index (default: `0`)
  - `:steps` — list of wizard step maps (see `render_wizard_step/1`) (required)
  - `:show_logo` — boolean (default: `true`)

  ## Example

      render_onboarding(%{
        version: "1.2.3",
        current_step: 0,
        steps: [...],
        show_logo: true
      })
  """
  @spec render_onboarding(map()) :: RenderNode.t()
  def render_onboarding(props) do
    version = Map.get(props, :version, "")
    current_step = Map.get(props, :current_step, 0)
    steps = Map.get(props, :steps, [])
    show_logo = Map.get(props, :show_logo, true)

    logo_node =
      if show_logo do
        stack(:vertical, [render_logo(), text("", Style.new())])
      else
        empty()
      end

    version_node =
      if version != "" do
        text("  v" <> version, @style_version)
      else
        empty()
      end

    welcome =
      stack(:vertical, [
        text("  Welcome to Claude Code!", @style_header),
        text("  Let's get you set up.", @style_normal),
        text("", Style.new())
      ])

    step_nodes =
      steps
      |> Enum.with_index()
      |> Enum.map(fn {step, idx} ->
        status =
          cond do
            idx < current_step -> :done
            idx == current_step -> :active
            true -> :pending
          end

        render_wizard_step(Map.put(step, :status, status))
      end)

    stack(:vertical, [logo_node, version_node, welcome | step_nodes])
  end

  @doc """
  Renders system diagnostics results (from `/doctor`).

  Accepts a props map with:
  - `:checks` — list of `%{name: string, status: :ok | :warning | :error, detail: string | nil}` (required)
  - `:title` — panel title (default: `"System Diagnostics"`)

  ## Example

      render_doctor_results(%{
        checks: [
          %{name: "API key", status: :ok, detail: nil},
          %{name: "Node.js", status: :warning, detail: "v16 detected, v20+ recommended"}
        ]
      })
  """
  @spec render_doctor_results(map()) :: RenderNode.t()
  def render_doctor_results(props) do
    checks = Map.get(props, :checks, [])
    title = Map.get(props, :title, "System Diagnostics")

    header = text(title, @style_header)
    divider = text(String.duplicate("─", 50), @style_border)

    rows =
      if checks == [] do
        [text("  No checks available.", @style_muted)]
      else
        Enum.map(checks, fn check ->
          {icon, style} = doctor_check_icon(check.status)

          detail_node =
            if check[:detail] do
              text("\n    " <> check.detail, @style_muted)
            else
              empty()
            end

          stack(:vertical, [
            stack(:horizontal, [
              text("  " <> icon <> " ", style),
              text(check.name, @style_normal)
            ]),
            detail_node
          ])
        end)
      end

    summary = build_doctor_summary(checks)

    summary_node =
      if summary != "" do
        stack(:vertical, [
          text("", Style.new()),
          divider,
          text("  " <> summary, @style_muted)
        ])
      else
        empty()
      end

    stack(:vertical, [header, divider | rows] ++ [summary_node])
  end

  @doc """
  Renders token usage and cost information.

  Accepts a props map with:
  - `:input_tokens` — integer (required)
  - `:output_tokens` — integer (required)
  - `:cache_read_tokens` — integer (default: `0`)
  - `:cache_write_tokens` — integer (default: `0`)
  - `:cost_usd` — float total cost in USD (default: `nil`, computed if not given)
  - `:session_cost_usd` — float cumulative session cost (default: `nil`)
  - `:compact` — boolean, single-line mode (default: `false`)

  ## Example

      render_cost_display(%{
        input_tokens: 4_200,
        output_tokens: 512,
        cache_read_tokens: 1_800,
        cost_usd: 0.0312
      })
  """
  @spec render_cost_display(map()) :: RenderNode.t()
  def render_cost_display(props) do
    input = Map.fetch!(props, :input_tokens)
    output = Map.fetch!(props, :output_tokens)
    cache_read = Map.get(props, :cache_read_tokens, 0)
    cache_write = Map.get(props, :cache_write_tokens, 0)
    cost_usd = Map.get(props, :cost_usd)
    session_cost = Map.get(props, :session_cost_usd)
    compact = Map.get(props, :compact, false)

    total_tokens = input + output

    if compact do
      cost_str =
        if cost_usd, do: "  $#{Float.round(cost_usd, 4)}", else: ""

      stack(:horizontal, [
        text("↑#{format_tokens(input)} ↓#{format_tokens(output)}", @style_muted),
        text(cost_str, @style_cost_value)
      ])
    else
      rows = [
        cost_row("Input tokens", format_tokens(input)),
        cost_row("Output tokens", format_tokens(output)),
        cost_row("Cache read", format_tokens(cache_read)),
        cost_row("Cache write", format_tokens(cache_write)),
        cost_row("Total tokens", format_tokens(total_tokens))
      ]

      cost_row_node =
        if cost_usd do
          cost_row("Request cost", "$" <> Float.to_string(Float.round(cost_usd, 6)))
        else
          empty()
        end

      session_row_node =
        if session_cost do
          cost_row("Session total", "$" <> Float.to_string(Float.round(session_cost, 4)))
        else
          empty()
        end

      stack(:vertical, rows ++ [cost_row_node, session_row_node])
    end
  end

  # ── TermUI.Component callback ───────────────────────────────────────────────

  @impl TermUI.Component
  def render(props, _area) do
    case Map.get(props, :view) do
      :wizard_step -> render_wizard_step(props)
      :sandbox_notice -> render_sandbox_notice(props)
      :help -> render_help(props)
      :onboarding -> render_onboarding(props)
      :doctor_results -> render_doctor_results(props)
      :cost_display -> render_cost_display(props)
      :logo -> render_logo()
      _ -> render_logo()
    end
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec wizard_step_style(atom()) :: {Style.t(), String.t()}
  defp wizard_step_style(:active), do: {@style_wizard_step_active, "▶"}
  defp wizard_step_style(:done), do: {@style_wizard_step_done, "✓"}
  defp wizard_step_style(:pending), do: {@style_wizard_step_pending, "○"}
  defp wizard_step_style(_), do: {@style_wizard_step_pending, "○"}

  @spec doctor_check_icon(atom()) :: {String.t(), Style.t()}
  defp doctor_check_icon(:ok), do: {"✓", @style_success}
  defp doctor_check_icon(:warning), do: {"⚠", @style_warning}
  defp doctor_check_icon(:error), do: {"✗", @style_error}
  defp doctor_check_icon(_), do: {"?", @style_muted}

  @spec build_doctor_summary([map()]) :: String.t()
  defp build_doctor_summary(checks) do
    ok = Enum.count(checks, &(&1.status == :ok))
    warnings = Enum.count(checks, &(&1.status == :warning))
    errors = Enum.count(checks, &(&1.status == :error))
    total = length(checks)

    cond do
      total == 0 -> ""
      errors > 0 -> "#{errors} issue#{plural(errors)} found, #{warnings} warning#{plural(warnings)}"
      warnings > 0 -> "#{warnings} warning#{plural(warnings)} — #{ok}/#{total} checks passed"
      true -> "All #{total} checks passed"
    end
  end

  @spec cost_row(String.t(), String.t()) :: RenderNode.t()
  defp cost_row(label, value) do
    label_padded = String.pad_trailing(label, 16)

    stack(:horizontal, [
      text("  " <> label_padded, @style_cost_label),
      text(value, @style_cost_value)
    ])
  end

  @spec format_tokens(non_neg_integer()) :: String.t()
  defp format_tokens(n) when n >= 1_000_000 do
    "#{Float.round(n / 1_000_000, 2)}M"
  end

  defp format_tokens(n) when n >= 1_000 do
    "#{Float.round(n / 1_000, 1)}K"
  end

  defp format_tokens(n), do: Integer.to_string(n)

  @spec plural(non_neg_integer()) :: String.t()
  defp plural(1), do: ""
  defp plural(_), do: "s"

  @spec keybindings(atom()) :: [{String.t(), [{String.t(), String.t()}]}]
  defp keybindings(:vim) do
    [
      {"Navigation", [
        {"j / k", "Move down / up"},
        {"gg / G", "Go to top / bottom"},
        {"Ctrl+d / u", "Half-page down / up"}
      ]},
      {"Editing", [
        {"i / a / A", "Enter insert mode"},
        {"Esc", "Normal mode"},
        {"dd", "Delete line"},
        {"u / Ctrl+r", "Undo / redo"}
      ]},
      {"Commands", [
        {":q / :qa", "Quit"},
        {":w", "Accept / submit"},
        {"/", "Search history"}
      ]}
    ]
  end

  defp keybindings(:plan) do
    [
      {"Plan mode", [
        {"Enter", "Submit plan"},
        {"Esc", "Exit plan mode"},
        {"Tab", "Cycle suggestions"}
      ]},
      {"General", common_bindings()}
    ]
  end

  defp keybindings(_normal) do
    [
      {"Input", [
        {"Enter", "Submit message"},
        {"Shift+Enter", "New line"},
        {"Ctrl+c", "Cancel / interrupt"},
        {"Ctrl+d", "Exit"}
      ]},
      {"Navigation", [
        {"↑ / ↓", "History / scroll"},
        {"Ctrl+p / n", "Previous / next message"},
        {"Ctrl+o", "Expand truncated output"}
      ]},
      {"General", common_bindings()}
    ]
  end

  @spec common_bindings() :: [{String.t(), String.t()}]
  defp common_bindings do
    [
      {"Ctrl+l", "Clear screen"},
      {"Esc", "Cancel current input"},
      {"/help", "Show this help"},
      {"/model", "Switch model"},
      {"/vim", "Toggle Vim mode"}
    ]
  end
end
