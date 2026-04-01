defmodule ClaudeCode.Views.Permissions do
  @moduledoc """
  Permission dialog views.

  Ported from: src/components/permissions/ (51 files)

  Renders allow/deny/always-allow tool permission dialogs for the terminal UI.
  All functions accept a props map and return an iodata-compatible string that
  can be written directly to the terminal via `IO.write/1`.

  ## ANSI colour conventions

  - Bold yellow `\\e[1;33m` — tool name / action heading
  - Dim `\\e[2m`           — secondary text (path, command details)
  - Bold red `\\e[1;31m`   — deny / destructive action warnings
  - Bold green `\\e[1;32m` — allow / safe action
  - Bold cyan `\\e[1;36m`  — always-allow option
  - Reset `\\e[0m`         — end of styled span
  - Underline `\\e[4m`     — keyboard shortcut character within option label

  ## Prop shapes (by function)

  ### `render_permission_prompt/1`

      %{
        tool_name:   String.t(),         # e.g. "Bash", "Write", "MCP:github"
        description: String.t() | nil,   # free-text description of the action
        details:     map() | nil,        # forwarded to render_tool_details/1
        selected:    :allow | :allow_always | :deny,
        on_allow:    (-> any()) | nil,
        on_allow_always: (-> any()) | nil,
        on_deny:     (-> any()) | nil
      }

  ### `render_tool_details/1`

      %{
        tool_name: String.t(),
        input:     map()        # raw tool input
      }

  ### `render_permission_options/1`

      %{
        selected: :allow | :allow_always | :deny
      }

  ### `render_computer_use_approval/1`

      %{
        action:      String.t(),   # e.g. "screenshot", "left_click"
        description: String.t() | nil,
        coordinate:  {integer(), integer()} | nil,
        text:        String.t() | nil
      }

  ### `render_bash_permission/1`

      %{
        command: String.t()
      }

  ### `render_file_permission/1`

      %{
        tool_name:  \"Write\" | \"Edit\" | \"MultiEdit\" | \"Read\",
        path:       String.t(),
        patch:      String.t() | nil,   # for Edit/MultiEdit
        line_count: non_neg_integer() | nil
      }

  ### `render_mcp_permission/1`

      %{
        server_name: String.t(),
        tool_name:   String.t(),
        input:       map()
      }
  """

  # ---------------------------------------------------------------------------
  # ANSI helpers
  # ---------------------------------------------------------------------------

  @reset "\e[0m"
  @bold "\e[1m"
  @dim "\e[2m"
  @underline "\e[4m"
  # Direct colours used for diff/patch preview and general colouring
  @red "\e[31m"
  @green "\e[32m"
  # @yellow and @cyan retained for MCP/computer-use colour extensions
  @yellow "\e[33m"
  @cyan "\e[36m"
  @bold_yellow "\e[1;33m"
  @bold_red "\e[1;31m"
  @bold_green "\e[1;32m"
  @bold_cyan "\e[1;36m"

  # Box-drawing characters for the dialog border
  @border_tl "╭"
  @border_tr "╮"
  @border_bl "╰"
  @border_br "╯"
  @border_h "─"
  @border_v "│"

  # Bullet / decoration chars
  @bullet "◆"
  @warn_bullet "⚠"
  # @check and @cross reserved for future use (status indicators)
  @arrow "›"

  # Max width of the dialog box (characters)
  @dialog_width 72

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Renders the main permission prompt dialog.

  Combines `render_tool_details/1` for the body and `render_permission_options/1`
  for the interactive option strip at the bottom.

  ## Example

      iex> alias ClaudeCode.Views.Permissions
      iex> out = Permissions.render_permission_prompt(%{
      ...>   tool_name: "Bash",
      ...>   description: "Run a shell command",
      ...>   details: %{tool_name: "Bash", input: %{"command" => "git status"}},
      ...>   selected: :allow
      ...> })
      iex> is_binary(out)
      true
  """
  @spec render_permission_prompt(map()) :: String.t()
  def render_permission_prompt(props) do
    tool_name = Map.get(props, :tool_name, "Tool")
    description = Map.get(props, :description)
    details = Map.get(props, :details)
    selected = Map.get(props, :selected, :allow)

    heading = "#{@bold_yellow}#{@bullet} #{tool_name} wants permission#{@reset}"
    desc_line = if description, do: "  #{@dim}#{description}#{@reset}\n", else: ""

    details_block =
      if details do
        render_tool_details(details)
      else
        ""
      end

    options_block = render_permission_options(%{selected: selected})

    box([heading], @dialog_width) <>
      desc_line <>
      details_block <>
      divider(@dialog_width) <>
      options_block
  end

  @doc """
  Renders the details section describing what the tool wants to do.

  Dispatches to the specialised renderer based on `tool_name`:
  - "Bash" → `render_bash_permission/1`
  - "Write" / "Edit" / "MultiEdit" / "Read" → `render_file_permission/1`
  - MCP tool (contains ":") → `render_mcp_permission/1`
  - Everything else → generic key/value input dump
  """
  @spec render_tool_details(map()) :: String.t()
  def render_tool_details(%{tool_name: tool_name, input: input} = props) do
    cond do
      tool_name == "Bash" ->
        command = Map.get(input, "command", Map.get(input, :command, ""))
        render_bash_permission(%{command: command})

      tool_name in ["Write", "Edit", "MultiEdit", "Read"] ->
        path = Map.get(input, "file_path", Map.get(input, :file_path, ""))
        patch = Map.get(input, "new_string", Map.get(input, :new_string))
        line_count = Map.get(input, "line_count", Map.get(input, :line_count))

        render_file_permission(%{
          tool_name: tool_name,
          path: path,
          patch: patch,
          line_count: line_count
        })

      String.contains?(tool_name, ":") ->
        [server | rest] = String.split(tool_name, ":", parts: 2)
        mcp_tool = List.first(rest, tool_name)

        render_mcp_permission(%{
          server_name: server,
          tool_name: mcp_tool,
          input: input
        })

      true ->
        render_generic_tool_details(props)
    end
  end

  @doc """
  Renders the three permission option buttons:
  Allow once / Allow always / Deny.

  The `selected` key controls which option has the highlighted indicator.
  Navigation hint is always shown at the bottom.
  """
  @spec render_permission_options(map()) :: String.t()
  def render_permission_options(props) do
    selected = Map.get(props, :selected, :allow)

    allow_label = format_option_label("Allow once", selected == :allow, @bold_green, "a")
    always_label = format_option_label("Allow always", selected == :allow_always, @bold_cyan, "s")
    deny_label = format_option_label("Deny", selected == :deny, @bold_red, "d")

    option_line = "  #{allow_label}  #{always_label}  #{deny_label}\n"
    nav_hint = "  #{@dim}↑↓ to select, Enter to confirm, Esc to cancel#{@reset}\n"

    option_line <> nav_hint
  end

  @doc """
  Renders the computer-use (codename "Chicago") action approval dialog.

  Shows a security warning banner plus the specific action being requested
  (e.g., a mouse click at given coordinates, a screenshot, a key press).
  """
  @spec render_computer_use_approval(map()) :: String.t()
  def render_computer_use_approval(props) do
    action = Map.get(props, :action, "unknown")
    description = Map.get(props, :description)
    coordinate = Map.get(props, :coordinate)
    text = Map.get(props, :text)

    warning = render_security_warning("Computer Use")

    action_line = "  #{@dim}Action:#{@reset} #{@yellow}#{@bold}#{format_computer_action(action)}#{@reset}\n"

    desc_line =
      if description, do: "  #{@dim}#{description}#{@reset}\n", else: ""

    coord_line =
      if coordinate do
        {x, y} = coordinate
        "  #{@dim}Coordinate: (#{x}, #{y})#{@reset}\n"
      else
        ""
      end

    text_line =
      if text do
        escaped = String.slice(text, 0, 60) |> safe_display()
        "  #{@dim}Text: #{escaped}#{@reset}\n"
      else
        ""
      end

    warning <> action_line <> desc_line <> coord_line <> text_line
  end

  @doc """
  Renders the Bash command permission display.

  Shows the full command with syntax highlighting hints (command in bold,
  arguments in normal weight). Long commands are truncated with an indicator.
  """
  @spec render_bash_permission(map()) :: String.t()
  def render_bash_permission(%{command: command}) do
    safe_cmd = safe_display(command)
    truncated = truncate_command(safe_cmd, @dialog_width - 8)

    # Split first word (command name) from rest for light styling
    {cmd_name, cmd_args} =
      case String.split(truncated, " ", parts: 2) do
        [name] -> {name, ""}
        [name, args] -> {name, " " <> args}
      end

    cmd_display = "#{@bold}#{cmd_name}#{@reset}#{cmd_args}"

    was_truncated = String.length(safe_cmd) > String.length(truncated)
    truncation_hint = if was_truncated, do: " #{@dim}…#{@reset}", else: ""

    label_line = "  #{@dim}Command:#{@reset}\n"
    cmd_line = "  #{@arrow} #{cmd_display}#{truncation_hint}\n"

    # Destructive command warning
    warning = if destructive_command?(command), do: render_destructive_warning(command), else: ""

    label_line <> cmd_line <> warning
  end

  @doc """
  Renders the file permission display for Read, Write, Edit, and MultiEdit.

  - **Read**      — shows path with a file icon
  - **Write**     — shows path and how many lines will be written
  - **Edit**      — shows path and a diff-like patch preview
  - **MultiEdit** — same as Edit, notes multiple blocks
  """
  @spec render_file_permission(map()) :: String.t()
  def render_file_permission(props) do
    tool_name = Map.get(props, :tool_name, "Write")
    path = Map.get(props, :path, "")
    patch = Map.get(props, :patch)
    line_count = Map.get(props, :line_count)

    formatted_path = format_path(path)
    verb = file_verb(tool_name)

    path_line = "  #{@dim}#{verb}:#{@reset}\n  #{@bold}#{formatted_path}#{@reset}\n"

    detail_line =
      cond do
        tool_name == "Read" ->
          ""

        patch != nil ->
          render_patch_preview(patch, tool_name)

        line_count != nil ->
          "  #{@dim}#{line_count} lines#{@reset}\n"

        true ->
          ""
      end

    path_line <> detail_line
  end

  @doc """
  Renders an MCP tool permission display.

  Shows the MCP server name, the specific tool being called, and a compact
  key → value listing of the tool's input parameters.
  """
  @spec render_mcp_permission(map()) :: String.t()
  def render_mcp_permission(props) do
    server_name = Map.get(props, :server_name, "mcp")
    tool_name = Map.get(props, :tool_name, "unknown")
    input = Map.get(props, :input, %{})

    server_line = "  #{@dim}MCP Server:#{@reset} #{@cyan}#{@bold}#{server_name}#{@reset}\n"
    tool_line = "  #{@dim}Tool:#{@reset}       #{@bold}#{tool_name}#{@reset}\n"

    input_block =
      if input == %{} do
        ""
      else
        params =
          input
          |> Enum.map(fn {k, v} ->
            key_str = to_string(k)
            val_str = inspect_value(v, @dialog_width - String.length(key_str) - 10)
            "    #{@dim}#{key_str}#{@reset}: #{val_str}"
          end)
          |> Enum.join("\n")

        "  #{@dim}Input:#{@reset}\n#{params}\n"
      end

    server_line <> tool_line <> input_block
  end

  # ---------------------------------------------------------------------------
  # Path / command formatting helpers
  # ---------------------------------------------------------------------------

  @doc """
  Formats a filesystem path for terminal display.

  Abbreviates the home directory prefix to `~` and dims the directory portion
  while keeping the file name in normal weight.

  ## Examples

      iex> ClaudeCode.Views.Permissions.format_path("/home/user/project/src/app.ex")
      "~/project/src/\\e[2mapp.ex\\e[0m"
  """
  @spec format_path(String.t()) :: String.t()
  def format_path(path) when is_binary(path) and path != "" do
    home = System.get_env("HOME") || ""

    shortened =
      if home != "" and String.starts_with?(path, home) do
        "~" <> String.slice(path, String.length(home)..-1//1)
      else
        path
      end

    # Dim the directory portion, brighten the filename
    dir = Path.dirname(shortened)
    base = Path.basename(shortened)

    if dir == "." do
      "#{@dim}#{base}#{@reset}"
    else
      "#{@dim}#{dir}/#{@reset}#{base}"
    end
  end

  def format_path(""), do: "(no path)"
  def format_path(nil), do: "(no path)"

  @doc """
  Returns `true` when `command` contains patterns associated with destructive
  shell operations: `rm -rf`, pipe to root write, `> /dev/*`, `dd if=`, etc.
  """
  @spec destructive_command?(String.t()) :: boolean()
  def destructive_command?(command) do
    patterns = [
      ~r/\brm\s+(-[a-zA-Z]*r[a-zA-Z]*f[a-zA-Z]*|-[a-zA-Z]*f[a-zA-Z]*r[a-zA-Z]*)\s/,
      ~r/>\s*\/dev\//,
      ~r/\bdd\s+if=/,
      ~r/\bmkfs\b/,
      ~r/\bfdisk\b/,
      ~r/\bshred\b/,
      ~r/\bwipe\b/,
      ~r/\bformat\b.*\/dev\//,
      ~r/sudo\s+rm\s+/,
      ~r/\|\s*(sudo\s+)?tee\s+\/etc\//
    ]

    Enum.any?(patterns, &Regex.match?(&1, command))
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Renders a titled box border around a list of content lines.
  @spec box([String.t()], non_neg_integer()) :: String.t()
  defp box(lines, width) do
    top = @border_tl <> String.duplicate(@border_h, width - 2) <> @border_tr <> "\n"
    bottom = @border_bl <> String.duplicate(@border_h, width - 2) <> @border_br <> "\n"

    content =
      lines
      |> Enum.map(fn line ->
        visible = strip_ansi(line)
        padding = max(0, width - 2 - String.length(visible))
        "#{@border_v} #{line}#{String.duplicate(" ", padding)}#{@border_v}\n"
      end)
      |> Enum.join()

    top <> content <> bottom
  end

  @spec divider(non_neg_integer()) :: String.t()
  defp divider(width), do: String.duplicate(@border_h, width) <> "\n"

  # Formats a single permission option with indicator and keyboard shortcut.
  @spec format_option_label(String.t(), boolean(), String.t(), String.t()) :: String.t()
  defp format_option_label(label, selected, color, shortcut) do
    indicator = if selected, do: "#{color}#{@bullet}#{@reset}", else: " "

    # Underline the matching shortcut character in the label
    labeled =
      case String.split(label, "", trim: true) |> Enum.find_index(&(String.downcase(&1) == shortcut)) do
        nil ->
          "#{color}#{label}#{@reset}"

        idx ->
          {before, [char | after_rest]} = Enum.split(String.graphemes(label), idx)
          before_str = Enum.join(before)
          after_str = Enum.join(after_rest)
          "#{color}#{before_str}#{@underline}#{char}#{@reset}#{color}#{after_str}#{@reset}"
      end

    "#{indicator} #{labeled}"
  end

  # Renders a security warning banner for sensitive operations.
  @spec render_security_warning(String.t()) :: String.t()
  defp render_security_warning(context) do
    "  #{@bold_red}#{@warn_bullet} #{context} requires elevated trust — review carefully#{@reset}\n"
  end

  # Renders a warning for destructive shell commands.
  @spec render_destructive_warning(String.t()) :: String.t()
  defp render_destructive_warning(command) do
    hint =
      cond do
        Regex.match?(~r/\brm\b/, command) -> "This will permanently delete files"
        Regex.match?(~r/\bdd\b/, command) -> "This can overwrite disk contents"
        Regex.match?(~r/\bmkfs\b/, command) -> "This will format a filesystem"
        true -> "This command may have irreversible effects"
      end

    "  #{@bold_red}#{@warn_bullet} #{hint}#{@reset}\n"
  end

  # Renders a short preview of an edit patch (old → new).
  @spec render_patch_preview(String.t(), String.t()) :: String.t()
  defp render_patch_preview(patch, tool_name) do
    max_lines = 5
    lines = String.split(patch, "\n") |> Enum.take(max_lines)

    header =
      case tool_name do
        "MultiEdit" -> "  #{@dim}Changes (multiple blocks):#{@reset}\n"
        _ -> "  #{@dim}Changes:#{@reset}\n"
      end

    formatted =
      lines
      |> Enum.map(fn line ->
        cond do
          String.starts_with?(line, "+") -> "  #{@green}#{line}#{@reset}"
          String.starts_with?(line, "-") -> "  #{@red}#{line}#{@reset}"
          true -> "  #{@dim}#{line}#{@reset}"
        end
      end)
      |> Enum.join("\n")

    total_lines = String.split(patch, "\n") |> length()
    ellipsis = if total_lines > max_lines, do: "\n  #{@dim}… +#{total_lines - max_lines} more lines#{@reset}", else: ""

    header <> formatted <> ellipsis <> "\n"
  end

  # Renders a generic tool input as a key → value list.
  @spec render_generic_tool_details(map()) :: String.t()
  defp render_generic_tool_details(%{tool_name: tool_name, input: input}) do
    header = "  #{@dim}Tool:#{@reset} #{@bold}#{tool_name}#{@reset}\n"

    params =
      input
      |> Enum.map(fn {k, v} ->
        key_str = to_string(k)
        val_str = inspect_value(v, @dialog_width - String.length(key_str) - 6)
        "  #{@dim}#{key_str}:#{@reset} #{val_str}"
      end)
      |> Enum.join("\n")

    if params == "" do
      header
    else
      header <> params <> "\n"
    end
  end

  # Truncates a shell command to `max_len` visible characters.
  @spec truncate_command(String.t(), non_neg_integer()) :: String.t()
  defp truncate_command(command, max_len) do
    # Replace embedded newlines with semicolons for single-line display
    normalised = command |> String.replace("\n", "; ") |> String.trim()

    if String.length(normalised) > max_len do
      String.slice(normalised, 0, max_len - 1)
    else
      normalised
    end
  end

  # Formats a computer-use action atom/string for human display.
  @spec format_computer_action(String.t() | atom()) :: String.t()
  defp format_computer_action(action) when is_atom(action), do: format_computer_action(to_string(action))

  defp format_computer_action(action) do
    action
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map(&String.capitalize/1)
    |> Enum.join(" ")
  end

  # Maps tool name to a human-readable verb.
  @spec file_verb(String.t()) :: String.t()
  defp file_verb("Write"), do: "Write to"
  defp file_verb("Edit"), do: "Edit"
  defp file_verb("MultiEdit"), do: "Edit (multiple)"
  defp file_verb("Read"), do: "Read"
  defp file_verb(other), do: other

  # Safe display: strips control characters other than ANSI sequences.
  @spec safe_display(String.t()) :: String.t()
  defp safe_display(str) do
    # Remove null bytes and C0 controls (0x00–0x1f) other than \n and \t,
    # but preserve ANSI escape sequences (0x1b = ESC).
    String.replace(str, ~r/[\x00-\x08\x0b\x0c\x0e-\x1a\x1c-\x1f]/, "")
  end

  # Inspects an arbitrary value for compact terminal display.
  @spec inspect_value(term(), non_neg_integer()) :: String.t()
  defp inspect_value(_value, max_len) when max_len <= 0, do: "…"

  defp inspect_value(value, max_len) when is_binary(value) do
    safe = safe_display(value)

    if String.length(safe) > max_len do
      String.slice(safe, 0, max_len - 1) <> "…"
    else
      safe
    end
  end

  defp inspect_value(value, max_len) do
    str = inspect(value, pretty: false, limit: 50)

    if String.length(str) > max_len do
      String.slice(str, 0, max_len - 1) <> "…"
    else
      str
    end
  end

  # Strips ANSI escape sequences to compute visible string length.
  @spec strip_ansi(String.t()) :: String.t()
  defp strip_ansi(str), do: String.replace(str, ~r/\e\[[0-9;]*[a-zA-Z]/, "")
end
