defmodule ClaudeCode.Views.Doctor do
  @moduledoc """
  Diagnostics screen.

  Ported from: src/screens/Doctor.tsx

  Displays a full system-health report: installation details, update channel,
  binary paths, environment variable validation, active MCP tools, loaded
  plugins, active agents, and context-window warnings.

  ## Entry point

  `render_doctor/1` — accepts a props map with all diagnostic data and returns
  a `TermUI.Component.RenderNode` tree ready for rendering.

  ## Usage

      ClaudeCode.Views.Doctor.render_doctor(%{
        diagnostic: diagnostic_info,
        agent_info: agent_info,
        context_warnings: warnings,
        version_lock_info: lock_info,
        tools: mcp_tools,
        plugin_errors: [],
        errors_excluding_mcp: [],
        env_validation_errors: [],
        updates_channel: "latest"
      })

  The caller (typically `ClaudeCode.Views.App`) is responsible for fetching the
  async data (version tags, diagnostic info, agent dirs) and passing the resolved
  values here as props. This module is a pure render function with no side
  effects.
  """

  use TermUI.Component

  alias TermUI.Component.RenderNode
  alias TermUI.Style

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_bold Style.new() |> Style.bold()
  @style_muted Style.new() |> Style.fg(:bright_black)
  @style_warning Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_ok Style.new() |> Style.fg(:green)
  @style_error Style.new() |> Style.fg(:red) |> Style.bold()
  @style_header Style.new() |> Style.fg(:bright_white) |> Style.bold()
  @style_label Style.new() |> Style.fg(:white)
  @style_path Style.new() |> Style.fg(:cyan)

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Renders the complete doctor (diagnostics) screen.

  Accepts a props map with:

  - `:diagnostic`              — `DiagnosticInfo` map or `nil` while loading
  - `:agent_info`              — `AgentInfo` map or `nil`
  - `:context_warnings`        — list of warning strings or `nil`
  - `:version_lock_info`       — `VersionLockInfo` map or `nil`
  - `:tools`                   — list of MCP tool maps (default: `[]`)
  - `:plugin_errors`           — list of plugin error maps (default: `[]`)
  - `:errors_excluding_mcp`    — list of settings validation errors (default: `[]`)
  - `:env_validation_errors`   — list of env-var validation errors (default: `[]`)
  - `:updates_channel`         — `"latest"` or `"stable"` (default: `"latest"`)
  - `:latest_version`          — String.t or nil (fetched async)
  - `:stable_version`          — String.t or nil (fetched async)
  - `:version_fetch_failed`    — boolean (default: `false`)

  Returns a `RenderNode` tree.
  """
  @spec render_doctor(map()) :: RenderNode.t()
  def render_doctor(props) do
    diagnostic = Map.get(props, :diagnostic)

    if is_nil(diagnostic) do
      render_loading()
    else
      render_full(props, diagnostic)
    end
  end

  # ── Private: loading state ─────────────────────────────────────────────────

  @spec render_loading() :: RenderNode.t()
  defp render_loading do
    box(
      [text("Checking installation status…", @style_muted)],
      style: Style.new() |> Style.fg(:white)
    )
  end

  # ── Private: full render ───────────────────────────────────────────────────

  @spec render_full(map(), map()) :: RenderNode.t()
  defp render_full(props, diagnostic) do
    sections = [
      render_diagnostics_section(diagnostic, props),
      render_updates_section(diagnostic, props),
      render_env_section(props),
      render_plugins_section(props),
      render_mcp_tools_section(props),
      render_agents_section(props),
      render_context_warnings_section(props),
      render_settings_errors_section(props),
      render_version_locks_section(props),
      render_dismiss_hint()
    ]

    non_empty = Enum.reject(sections, &is_empty_node?/1)
    stack(:vertical, non_empty, style: Style.new())
  end

  # ── Section: Diagnostics ──────────────────────────────────────────────────

  @spec render_diagnostics_section(map(), map()) :: RenderNode.t()
  defp render_diagnostics_section(diagnostic, _props) do
    version = Map.get(diagnostic, :version, "unknown")
    installation_type = Map.get(diagnostic, :installation_type, "unknown")
    installation_path = Map.get(diagnostic, :installation_path)
    invoked_binary = Map.get(diagnostic, :invoked_binary)
    package_manager = Map.get(diagnostic, :package_manager)
    config_install_method = Map.get(diagnostic, :config_install_method)
    ripgrep_status = Map.get(diagnostic, :ripgrep_status, %{})
    recommendation = Map.get(diagnostic, :recommendation)
    multiple_installations = Map.get(diagnostic, :multiple_installations, [])
    warnings = Map.get(diagnostic, :warnings, [])

    rg_ok = Map.get(ripgrep_status, :working, false)
    rg_mode = Map.get(ripgrep_status, :mode, "system")
    rg_path = Map.get(ripgrep_status, :system_path)

    rg_source =
      case rg_mode do
        "embedded" -> "bundled"
        "builtin" -> "vendor"
        _ -> rg_path || "system"
      end

    rg_status_text = if rg_ok, do: "OK", else: "Not working"

    lines =
      [
        text("Diagnostics", @style_header),
        text("└ Currently running: #{installation_type} (#{version})", @style_label),
        package_manager && text("└ Package manager: #{package_manager}", @style_label),
        installation_path && text("└ Path: #{installation_path}", @style_path),
        invoked_binary && text("└ Invoked: #{invoked_binary}", @style_path),
        config_install_method &&
          text("└ Config install method: #{config_install_method}", @style_label),
        text("└ Search: #{rg_status_text} (#{rg_source})", @style_label),
        render_recommendation(recommendation),
        render_multiple_installations(multiple_installations),
        render_diagnostic_warnings(warnings)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&is_empty_node?/1)

    stack(:vertical, lines)
  end

  @spec render_recommendation(String.t() | nil) :: RenderNode.t() | nil
  defp render_recommendation(nil), do: nil

  defp render_recommendation(recommendation) do
    [line1 | rest] = String.split(recommendation, "\n", parts: 2)
    line2 = List.first(rest, "")

    nodes = [
      empty(),
      text("Recommendation: #{line1}", @style_warning),
      if(line2 != "", do: text(line2, @style_muted))
    ]

    stack(:vertical, Enum.reject(nodes, &is_nil/1))
  end

  @spec render_multiple_installations([String.t()]) :: RenderNode.t() | nil
  defp render_multiple_installations([]), do: nil
  defp render_multiple_installations([_]), do: nil

  defp render_multiple_installations(installations) do
    items = Enum.map(installations, &text("  #{&1}", @style_muted))

    stack(:vertical, [
      empty(),
      text("Warning: Multiple installations found", @style_warning)
      | items
    ])
  end

  @spec render_diagnostic_warnings([String.t()]) :: RenderNode.t() | nil
  defp render_diagnostic_warnings([]), do: nil

  defp render_diagnostic_warnings(warnings) do
    items = Enum.map(warnings, &text(&1, @style_warning))
    stack(:vertical, [empty() | items])
  end

  # ── Section: Updates ──────────────────────────────────────────────────────

  @spec render_updates_section(map(), map()) :: RenderNode.t()
  defp render_updates_section(diagnostic, props) do
    package_manager = Map.get(diagnostic, :package_manager)
    auto_updates = Map.get(diagnostic, :auto_updates, "disabled")
    has_update_perms = Map.get(diagnostic, :has_update_permissions)
    latest_version = Map.get(props, :latest_version)
    stable_version = Map.get(props, :stable_version)
    version_fetch_failed = Map.get(props, :version_fetch_failed, false)

    updates_text =
      if package_manager, do: "Managed by package manager", else: auto_updates

    version_line =
      cond do
        version_fetch_failed ->
          text("└ Failed to fetch versions", @style_muted)

        latest_version ->
          lines = [
            stable_version && text("└ Stable version: #{stable_version}", @style_label),
            text("└ Latest version: #{latest_version}", @style_label)
          ]

          stack(:vertical, Enum.reject(lines, &is_nil/1))

        true ->
          text("└ Fetching version info…", @style_muted)
      end

    perms_line =
      if is_nil(has_update_perms) do
        nil
      else
        perms_text = if has_update_perms, do: "Yes", else: "No (requires sudo)"
        text("└ Update permissions: #{perms_text}", @style_label)
      end

    lines =
      [
        empty(),
        text("Updates", @style_header),
        text("└ Auto-updates: #{updates_text}", @style_label),
        version_line,
        perms_line
      ]
      |> Enum.reject(&is_nil/1)

    stack(:vertical, lines)
  end

  # ── Section: Environment variables ────────────────────────────────────────

  @spec render_env_section(map()) :: RenderNode.t()
  defp render_env_section(props) do
    errors = Map.get(props, :env_validation_errors, [])

    if Enum.empty?(errors) do
      empty()
    else
      items = Enum.map(errors, fn err ->
        name = Map.get(err, :name, "?")
        message = Map.get(err, :message, "invalid")
        text("#{name}: #{message}", @style_error)
      end)

      stack(:vertical, [empty(), text("Environment Errors", @style_header) | items])
    end
  end

  # ── Section: Plugins ──────────────────────────────────────────────────────

  @spec render_plugins_section(map()) :: RenderNode.t()
  defp render_plugins_section(props) do
    errors = Map.get(props, :plugin_errors, [])

    if Enum.empty?(errors) do
      empty()
    else
      items = Enum.map(errors, fn err ->
        plugin_name = Map.get(err, :plugin_name, "unknown")
        message = Map.get(err, :message, "error")
        text("#{plugin_name}: #{message}", @style_error)
      end)

      stack(:vertical, [empty(), text("Plugin Errors", @style_header) | items])
    end
  end

  # ── Section: MCP tools ────────────────────────────────────────────────────

  @spec render_mcp_tools_section(map()) :: RenderNode.t()
  defp render_mcp_tools_section(props) do
    tools = Map.get(props, :tools, [])

    if Enum.empty?(tools) do
      empty()
    else
      tool_items = Enum.map(tools, fn tool ->
        name = Map.get(tool, :name, "?")
        desc = Map.get(tool, :description)
        desc_suffix = if desc, do: " — #{String.slice(desc, 0, 60)}", else: ""
        text("  #{name}#{desc_suffix}", @style_muted)
      end)

      stack(:vertical, [
        empty(),
        text("MCP Tools (#{length(tools)})", @style_header)
        | tool_items
      ])
    end
  end

  # ── Section: Agents ───────────────────────────────────────────────────────

  @spec render_agents_section(map()) :: RenderNode.t()
  defp render_agents_section(props) do
    agent_info = Map.get(props, :agent_info)

    if is_nil(agent_info) do
      empty()
    else
      active_agents = Map.get(agent_info, :active_agents, [])
      user_agents_dir = Map.get(agent_info, :user_agents_dir, "~/.claude/agents")
      project_agents_dir = Map.get(agent_info, :project_agents_dir, ".claude/agents")
      user_dir_exists = Map.get(agent_info, :user_dir_exists, false)
      project_dir_exists = Map.get(agent_info, :project_dir_exists, false)
      failed_files = Map.get(agent_info, :failed_files, [])

      agent_items = Enum.map(active_agents, fn agent ->
        agent_type = Map.get(agent, :agent_type, "?")
        source = Map.get(agent, :source, "unknown")
        text("  #{agent_type} (#{source})", @style_muted)
      end)

      dir_lines = [
        text("└ User agents: #{user_agents_dir} #{if user_dir_exists, do: "(exists)", else: "(not found)"}", @style_label),
        text("└ Project agents: #{project_agents_dir} #{if project_dir_exists, do: "(exists)", else: "(not found)"}", @style_label)
      ]

      failure_lines = Enum.map(failed_files, fn f ->
        path = Map.get(f, :path, "?")
        err = Map.get(f, :error, "error")
        text("  Failed: #{path}: #{err}", @style_error)
      end)

      count_text = "Active Agents (#{length(active_agents)})"

      all_lines =
        [empty(), text(count_text, @style_header)] ++
          agent_items ++ dir_lines ++ failure_lines

      stack(:vertical, all_lines)
    end
  end

  # ── Section: Context warnings ─────────────────────────────────────────────

  @spec render_context_warnings_section(map()) :: RenderNode.t()
  defp render_context_warnings_section(props) do
    warnings = Map.get(props, :context_warnings, [])

    cond do
      is_nil(warnings) -> empty()
      Enum.empty?(warnings) -> empty()
      true ->
        items = Enum.map(warnings, &text("  #{&1}", @style_warning))
        stack(:vertical, [empty(), text("Context Warnings", @style_header) | items])
    end
  end

  # ── Section: Settings validation errors ───────────────────────────────────

  @spec render_settings_errors_section(map()) :: RenderNode.t()
  defp render_settings_errors_section(props) do
    errors = Map.get(props, :errors_excluding_mcp, [])

    if Enum.empty?(errors) do
      empty()
    else
      items = Enum.map(errors, fn err ->
        key = Map.get(err, :key, "?")
        message = Map.get(err, :message, "invalid")
        text("  #{key}: #{message}", @style_error)
      end)

      stack(:vertical, [
        empty(),
        text("Invalid Settings", @style_bold)
        | items
      ])
    end
  end

  # ── Section: Version lock info ────────────────────────────────────────────

  @spec render_version_locks_section(map()) :: RenderNode.t()
  defp render_version_locks_section(props) do
    lock_info = Map.get(props, :version_lock_info)

    cond do
      is_nil(lock_info) ->
        empty()

      not Map.get(lock_info, :enabled, false) ->
        empty()

      true ->
        locks = Map.get(lock_info, :locks, [])
        locks_dir = Map.get(lock_info, :locks_dir, "")
        stale_cleaned = Map.get(lock_info, :stale_locks_cleaned, 0)

        lock_items = Enum.map(locks, fn lock ->
          pid = Map.get(lock, :pid, "?")
          version = Map.get(lock, :version, "?")
          text("  PID #{pid}: #{version}", @style_muted)
        end)

        stale_line =
          if stale_cleaned > 0,
            do: [text("└ Cleaned #{stale_cleaned} stale lock(s)", @style_muted)],
            else: []

        all_lines =
          [
            empty(),
            text("Version Locks", @style_header),
            text("└ Locks directory: #{locks_dir}", @style_path)
          ] ++ lock_items ++ stale_line

        stack(:vertical, all_lines)
    end
  end

  # ── Dismiss hint ──────────────────────────────────────────────────────────

  @spec render_dismiss_hint() :: RenderNode.t()
  defp render_dismiss_hint do
    stack(:vertical, [
      empty(),
      text("Press Enter to continue", @style_muted)
    ])
  end

  # ── Utility ───────────────────────────────────────────────────────────────

  @spec is_empty_node?(RenderNode.t()) :: boolean()
  defp is_empty_node?(%RenderNode{type: :empty}), do: true
  defp is_empty_node?(_), do: false
end
