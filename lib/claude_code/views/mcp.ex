defmodule ClaudeCode.Views.MCP do
  @moduledoc """
  MCP server management UI views.

  Ported from: src/components/mcp/ (13 files)

  Renders MCP server lists, individual server status, tool listings, and
  the server approval dialog. All functions return `TermUI.Component.RenderNode`
  trees that can be composed into a larger UI.

  ## Functions

  - `render_mcp_server_list/1` — list of connected MCP servers
  - `render_mcp_server_status/1` — single server status row
  - `render_mcp_tool_list/1` — tools exposed by an MCP server
  - `render_mcp_approval/1` — MCP server approval dialog
  """

  use TermUI.Component

  alias TermUI.Component.RenderNode
  alias TermUI.Renderer.Style

  # ── Types ──────────────────────────────────────────────────────────────────

  @type server_status :: :connected | :connecting | :failed | :needs_auth | :reconnecting

  @type server :: %{
          name: String.t(),
          status: server_status(),
          tools: [tool()],
          resources: [map()],
          error: String.t() | nil
        }

  @type tool :: %{
          name: String.t(),
          description: String.t() | nil,
          input_schema: map() | nil
        }

  # ── Styles ─────────────────────────────────────────────────────────────────

  @style_header Style.new() |> Style.fg(:bright_white) |> Style.bold()
  @style_connected Style.new() |> Style.fg(:green)
  @style_connecting Style.new() |> Style.fg(:yellow)
  @style_failed Style.new() |> Style.fg(:red)
  @style_needs_auth Style.new() |> Style.fg(:magenta)
  @style_reconnecting Style.new() |> Style.fg(:yellow) |> Style.dim()
  @style_muted Style.new() |> Style.fg(:bright_black)
  @style_tool_name Style.new() |> Style.fg(:cyan)
  @style_label Style.new() |> Style.fg(:white) |> Style.bold()
  @style_border Style.new() |> Style.fg(:bright_black)
  @style_warning Style.new() |> Style.fg(:yellow) |> Style.bold()
  @style_danger Style.new() |> Style.fg(:red) |> Style.bold()
  @style_normal Style.new() |> Style.fg(:white)

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Renders a list of all MCP servers and their connection status.

  Accepts a props map with:
  - `:servers` — list of `t:server/0` maps (required)
  - `:title` — optional header string (default: `"MCP Servers"`)
  - `:show_tools` — boolean, show tool counts (default: `true`)

  ## Example

      render_mcp_server_list(%{
        servers: [%{name: "filesystem", status: :connected, tools: [...], ...}]
      })
  """
  @spec render_mcp_server_list(map()) :: RenderNode.t()
  def render_mcp_server_list(props) do
    servers = Map.get(props, :servers, [])
    title = Map.get(props, :title, "MCP Servers")
    show_tools = Map.get(props, :show_tools, true)

    header = text(title, @style_header)
    divider = text(String.duplicate("─", 40), @style_border)

    rows =
      if servers == [] do
        [text("  No MCP servers configured.", @style_muted)]
      else
        Enum.map(servers, fn server ->
          render_mcp_server_status(%{server: server, show_tools: show_tools})
        end)
      end

    stack(:vertical, [header, divider | rows])
  end

  @doc """
  Renders a single MCP server status row.

  Accepts a props map with:
  - `:server` — a `t:server/0` map (required)
  - `:show_tools` — boolean, show tool count suffix (default: `true`)

  Status indicators:
  - `:connected` → `●` green
  - `:connecting` → `◌` yellow
  - `:failed` → `✗` red
  - `:needs_auth` → `⚿` magenta
  - `:reconnecting` → `↻` yellow dim

  ## Example

      render_mcp_server_status(%{
        server: %{name: "github", status: :connected, tools: [...], error: nil}
      })
  """
  @spec render_mcp_server_status(map()) :: RenderNode.t()
  def render_mcp_server_status(props) do
    server = Map.fetch!(props, :server)
    show_tools = Map.get(props, :show_tools, true)

    {indicator, style} = status_indicator(server.status)
    name_text = text("  " <> server.name, @style_normal)
    indicator_node = text(indicator <> " ", style)

    tool_count_node =
      if show_tools and server.status == :connected do
        count = length(Map.get(server, :tools, []))
        text("  (#{count} tool#{if count == 1, do: "", else: "s"})", @style_muted)
      else
        empty()
      end

    error_node =
      if server.status == :failed and server.error do
        text("\n    Error: " <> server.error, @style_failed)
      else
        empty()
      end

    stack(:vertical, [
      stack(:horizontal, [indicator_node, name_text, tool_count_node]),
      error_node
    ])
  end

  @doc """
  Renders the list of tools provided by a single MCP server.

  Accepts a props map with:
  - `:server_name` — string name of the server (required)
  - `:tools` — list of `t:tool/0` maps (required)
  - `:show_descriptions` — boolean, show tool descriptions (default: `true`)

  ## Example

      render_mcp_tool_list(%{
        server_name: "filesystem",
        tools: [%{name: "read_file", description: "Read a file", input_schema: nil}]
      })
  """
  @spec render_mcp_tool_list(map()) :: RenderNode.t()
  def render_mcp_tool_list(props) do
    server_name = Map.fetch!(props, :server_name)
    tools = Map.get(props, :tools, [])
    show_descriptions = Map.get(props, :show_descriptions, true)

    header =
      stack(:horizontal, [
        text("Tools from ", @style_label),
        text(server_name, @style_tool_name)
      ])

    divider = text(String.duplicate("─", 40), @style_border)

    rows =
      if tools == [] do
        [text("  No tools available.", @style_muted)]
      else
        Enum.map(tools, fn tool ->
          tool_row(tool, show_descriptions)
        end)
      end

    stack(:vertical, [header, divider | rows])
  end

  @doc """
  Renders the MCP server approval dialog.

  Shown when a new MCP server requests connection and is not yet trusted.

  Accepts a props map with:
  - `:server_name` — string (required)
  - `:server_url` — string transport URL (required)
  - `:tools` — list of `t:tool/0` maps (required)
  - `:scope` — `:local` | `:project` | `:global`, where approval would be saved
    (default: `:local`)

  ## Example

      render_mcp_approval(%{
        server_name: "my-server",
        server_url: "http://localhost:3000",
        tools: [...],
        scope: :project
      })
  """
  @spec render_mcp_approval(map()) :: RenderNode.t()
  def render_mcp_approval(props) do
    server_name = Map.fetch!(props, :server_name)
    server_url = Map.fetch!(props, :server_url)
    tools = Map.get(props, :tools, [])
    scope = Map.get(props, :scope, :local)

    title = text("⚠  New MCP Server Requesting Connection", @style_warning)
    divider = text(String.duplicate("─", 50), @style_border)

    server_info =
      stack(:vertical, [
        stack(:horizontal, [
          text("  Server: ", @style_label),
          text(server_name, @style_tool_name)
        ]),
        stack(:horizontal, [
          text("  URL:    ", @style_label),
          text(server_url, @style_muted)
        ])
      ])

    tool_section =
      if tools == [] do
        text("  No tools will be granted.", @style_muted)
      else
        tool_lines =
          tools
          |> Enum.take(10)
          |> Enum.map(fn t -> text("    • " <> t.name, @style_tool_name) end)

        overflow_line =
          if length(tools) > 10 do
            [text("    … and #{length(tools) - 10} more", @style_muted)]
          else
            []
          end

        stack(:vertical, [
          text("  Tools that will be available:", @style_label)
          | tool_lines ++ overflow_line
        ])
      end

    scope_label = scope_description(scope)

    scope_line =
      stack(:horizontal, [
        text("  Approval saved to: ", @style_label),
        text(scope_label, @style_muted)
      ])

    actions =
      stack(:horizontal, [
        text("  [y] Allow  ", @style_connected),
        text("[n] Deny  ", @style_danger),
        text("[t] Trust always", @style_warning)
      ])

    stack(:vertical, [
      title,
      divider,
      server_info,
      text("", @style_normal),
      tool_section,
      text("", @style_normal),
      scope_line,
      text("", @style_normal),
      divider,
      actions
    ])
  end

  # ── TermUI.Component callback ───────────────────────────────────────────────

  @impl TermUI.Component
  def render(props, _area) do
    case Map.get(props, :view) do
      :server_list -> render_mcp_server_list(props)
      :server_status -> render_mcp_server_status(props)
      :tool_list -> render_mcp_tool_list(props)
      :approval -> render_mcp_approval(props)
      _ -> render_mcp_server_list(props)
    end
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec status_indicator(server_status()) :: {String.t(), Style.t()}
  defp status_indicator(:connected), do: {"●", @style_connected}
  defp status_indicator(:connecting), do: {"◌", @style_connecting}
  defp status_indicator(:failed), do: {"✗", @style_failed}
  defp status_indicator(:needs_auth), do: {"⚿", @style_needs_auth}
  defp status_indicator(:reconnecting), do: {"↻", @style_reconnecting}
  defp status_indicator(_), do: {"?", @style_muted}

  @spec tool_row(tool(), boolean()) :: RenderNode.t()
  defp tool_row(tool, show_description) do
    name_node = text("  • " <> tool.name, @style_tool_name)

    if show_description and tool[:description] && tool.description != "" do
      desc_node = text("    " <> tool.description, @style_muted)
      stack(:vertical, [name_node, desc_node])
    else
      name_node
    end
  end

  @spec scope_description(atom()) :: String.t()
  defp scope_description(:local), do: "local settings (~/.claude/settings.json)"
  defp scope_description(:project), do: "project settings (.claude/settings.json)"
  defp scope_description(:global), do: "global settings (~/.claude/settings.json)"
  defp scope_description(_), do: "local settings"
end
