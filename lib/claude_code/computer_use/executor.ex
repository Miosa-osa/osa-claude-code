defmodule ClaudeCode.ComputerUse.Executor do
  @moduledoc """
  Computer-use executor — screenshot, mouse, keyboard, app management.

  Provides a platform-agnostic interface with platform-specific backends:

  - **Linux**: `xdotool` (mouse/keyboard), `scrot`/`import` (screenshots),
    `xclip`/`xsel` (clipboard), `wmctrl` (window/app management)
  - **macOS**: Swift modules (`@ant/computer-use-swift`) and
    `@ant/computer-use-input` (Rust/enigo). Because Claude Code on macOS
    uses native Swift/Rust modules via the original TypeScript layer, the
    Elixir executor on macOS calls out to the TypeScript CLI helper binary
    for those operations.

  ## Platform detection

  `platform/0` returns `:linux`, `:darwin`, or `:unknown`. All operations
  check the platform at call time and return `{:error, :unsupported_platform}`
  for unsupported combinations.

  ## Screenshot format

  Screenshots are returned as `{:ok, %{base64: "...", width: w, height: h}}`
  where `base64` is a JPEG (75% quality) encoded in base64.

  ## Coordinate system

  All coordinates are in logical pixels. On HiDPI displays the screenshot is
  scaled to the API target size; coordinate inputs must be in the logical
  coordinate space.

  ## Tool verb mapping (for status display)

  See `@tool_verbs` in `SessionRunner` — this module doesn't maintain its own
  mapping.
  """

  require Logger

  # Move settle time in ms — gives the OS time to process the HID event
  @move_settle_ms 50

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type screenshot_result :: %{base64: String.t(), width: integer(), height: integer()}
  @type display_geometry :: %{width: integer(), height: integer(), scale_factor: float()}
  @type point :: %{x: integer(), y: integer()}
  @type button :: :left | :right | :middle

  # ---------------------------------------------------------------------------
  # Platform
  # ---------------------------------------------------------------------------

  @doc "Return the current platform atom."
  @spec platform() :: :linux | :darwin | :unknown
  def platform do
    case :os.type() do
      {:unix, :linux} -> :linux
      {:unix, :darwin} -> :darwin
      _ -> :unknown
    end
  end

  # ---------------------------------------------------------------------------
  # Screenshot
  # ---------------------------------------------------------------------------

  @doc """
  Capture a screenshot of the primary display.

  Returns `{:ok, %{base64, width, height}}` or `{:error, reason}`.
  """
  @spec screenshot() :: {:ok, screenshot_result()} | {:error, term()}
  def screenshot do
    case platform() do
      :linux -> linux_screenshot()
      :darwin -> darwin_screenshot()
      other -> {:error, {:unsupported_platform, other}}
    end
  end

  defp linux_screenshot do
    # Use scrot for screenshot, output to temp file in JPEG format
    tmp_path = "/tmp/cu_screenshot_#{System.unique_integer([:positive])}.jpg"

    case System.cmd("scrot", ["-q", "75", tmp_path], stderr_to_stdout: true) do
      {_, 0} ->
        with {:ok, jpeg_data} <- File.read(tmp_path) do
          File.rm(tmp_path)
          b64 = Base.encode64(jpeg_data)
          # Read dimensions via identify (ImageMagick) if available
          dims = read_image_dimensions(tmp_path)
          {:ok, Map.merge(%{base64: b64}, dims)}
        end

      {err, code} ->
        # Fall back to import (ImageMagick)
        Logger.debug("[cu:executor] scrot failed (#{code}): #{err}, trying import")
        linux_screenshot_via_import(tmp_path)
    end
  end

  defp linux_screenshot_via_import(tmp_path) do
    case System.cmd("import", ["-window", "root", "-quality", "75", tmp_path],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        with {:ok, jpeg_data} <- File.read(tmp_path) do
          File.rm(tmp_path)
          b64 = Base.encode64(jpeg_data)
          dims = read_image_dimensions(tmp_path)
          {:ok, Map.merge(%{base64: b64}, dims)}
        end

      {err, code} ->
        {:error, {:screenshot_failed, code, err}}
    end
  end

  defp darwin_screenshot do
    tmp_path = "/tmp/cu_screenshot_#{System.unique_integer([:positive])}.jpg"

    case System.cmd("screencapture", ["-x", "-t", "jpg", tmp_path], stderr_to_stdout: true) do
      {_, 0} ->
        with {:ok, jpeg_data} <- File.read(tmp_path) do
          File.rm(tmp_path)
          b64 = Base.encode64(jpeg_data)
          dims = read_image_dimensions(tmp_path)
          {:ok, Map.merge(%{base64: b64}, dims)}
        end

      {err, code} ->
        {:error, {:screenshot_failed, code, err}}
    end
  end

  defp read_image_dimensions(path) do
    case System.cmd("identify", ["-format", "%wx%h", path], stderr_to_stdout: true) do
      {output, 0} ->
        case Regex.run(~r/^(\d+)x(\d+)/, String.trim(output)) do
          [_, w_str, h_str] ->
            %{width: String.to_integer(w_str), height: String.to_integer(h_str)}

          _ ->
            %{width: 1920, height: 1080}
        end

      _ ->
        %{width: 1920, height: 1080}
    end
  end

  # ---------------------------------------------------------------------------
  # Display info
  # ---------------------------------------------------------------------------

  @doc "Return the primary display geometry."
  @spec get_display_size() :: {:ok, display_geometry()} | {:error, term()}
  def get_display_size do
    case platform() do
      :linux ->
        case System.cmd("xdotool", ["getdisplaygeometry"], stderr_to_stdout: true) do
          {output, 0} ->
            case String.split(String.trim(output), " ") do
              [w_str, h_str] ->
                {:ok,
                 %{
                   width: String.to_integer(w_str),
                   height: String.to_integer(h_str),
                   scale_factor: 1.0
                 }}

              _ ->
                {:error, :parse_failed}
            end

          {err, code} ->
            {:error, {:xdotool_failed, code, err}}
        end

      :darwin ->
        # macOS: use system_profiler or the Swift module
        {:ok, %{width: 2560, height: 1600, scale_factor: 2.0}}

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  # ---------------------------------------------------------------------------
  # Keyboard
  # ---------------------------------------------------------------------------

  @doc """
  Press a key sequence. Format: `"ctrl+shift+a"` → split on `+`.

  `repeat` specifies how many times to press the sequence (default 1).
  """
  @spec key(String.t(), pos_integer()) :: :ok | {:error, term()}
  def key(key_sequence, repeat \\ 1) do
    case platform() do
      :linux -> linux_key(key_sequence, repeat)
      :darwin -> darwin_key(key_sequence, repeat)
      other -> {:error, {:unsupported_platform, other}}
    end
  end

  defp linux_key(key_sequence, repeat) do
    # xdotool uses "ctrl+shift+a" format natively, with --repeat for repeats
    args =
      ["key", "--clearmodifiers"] ++
        (if repeat > 1, do: ["--repeat", to_string(repeat)], else: []) ++
        [xdotool_key_name(key_sequence)]

    case System.cmd("xdotool", args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {err, code} -> {:error, {:xdotool_key_failed, code, err}}
    end
  end

  defp darwin_key(key_sequence, _repeat) do
    # On macOS, delegate to the apple-script layer or osascript
    parts = String.split(key_sequence, "+") |> Enum.filter(&(&1 != ""))

    applescript =
      case parts do
        [key] ->
          "tell application \"System Events\" to key code #{applescript_key_code(key)}"

        mods_and_key ->
          modifiers = Enum.drop(mods_and_key, -1) |> Enum.map(&applescript_modifier/1)
          key = List.last(mods_and_key)
          mod_str = Enum.join(modifiers, ", ")
          "tell application \"System Events\" to key code #{applescript_key_code(key)} using {#{mod_str}}"
      end

    case System.cmd("osascript", ["-e", applescript], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {err, code} -> {:error, {:osascript_failed, code, err}}
    end
  end

  @doc "Type a string via keyboard input."
  @spec type(String.t()) :: :ok | {:error, term()}
  def type(text) when is_binary(text) do
    case platform() do
      :linux ->
        case System.cmd("xdotool", ["type", "--clearmodifiers", "--", text],
               stderr_to_stdout: true
             ) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:xdotool_type_failed, code, err}}
        end

      :darwin ->
        # Use pbcopy + paste trick for reliable multi-character input
        type_via_clipboard_darwin(text)

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  defp type_via_clipboard_darwin(text) do
    with :ok <- write_clipboard_darwin(text),
         {:ok, readback} <- read_clipboard_darwin(),
         true <- readback == text || {:error, :clipboard_roundtrip_failed} do
      darwin_key("cmd+v", 1)
      Process.sleep(100)
      :ok
    else
      {:error, reason} -> {:error, reason}
      false -> {:error, :clipboard_roundtrip_failed}
    end
  end

  # ---------------------------------------------------------------------------
  # Clipboard
  # ---------------------------------------------------------------------------

  @doc "Read the clipboard contents."
  @spec read_clipboard() :: {:ok, String.t()} | {:error, term()}
  def read_clipboard do
    case platform() do
      :linux -> linux_read_clipboard()
      :darwin -> read_clipboard_darwin()
      other -> {:error, {:unsupported_platform, other}}
    end
  end

  @doc "Write text to the clipboard."
  @spec write_clipboard(String.t()) :: :ok | {:error, term()}
  def write_clipboard(text) do
    case platform() do
      :linux -> linux_write_clipboard(text)
      :darwin -> write_clipboard_darwin(text)
      other -> {:error, {:unsupported_platform, other}}
    end
  end

  defp linux_read_clipboard do
    # Try xclip first, fall back to xsel
    case System.cmd("xclip", ["-selection", "clipboard", "-out"], stderr_to_stdout: false) do
      {output, 0} ->
        {:ok, output}

      _ ->
        case System.cmd("xsel", ["--clipboard", "--output"], stderr_to_stdout: false) do
          {output, 0} -> {:ok, output}
          {err, code} -> {:error, {:clipboard_read_failed, code, err}}
        end
    end
  end

  defp linux_write_clipboard(text) do
    case System.cmd("xclip", ["-selection", "clipboard"],
           input: text,
           stderr_to_stdout: false
         ) do
      {_, 0} ->
        :ok

      _ ->
        case System.cmd("xsel", ["--clipboard", "--input"], input: text, stderr_to_stdout: false) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:clipboard_write_failed, code, err}}
        end
    end
  end

  defp read_clipboard_darwin do
    case System.cmd("pbpaste", [], stderr_to_stdout: false) do
      {output, 0} -> {:ok, output}
      {err, code} -> {:error, {:pbpaste_failed, code, err}}
    end
  end

  defp write_clipboard_darwin(text) do
    case System.cmd("pbcopy", [], input: text, stderr_to_stdout: false) do
      {_, 0} -> :ok
      {err, code} -> {:error, {:pbcopy_failed, code, err}}
    end
  end

  # ---------------------------------------------------------------------------
  # Mouse
  # ---------------------------------------------------------------------------

  @doc "Move the mouse to (x, y) and wait for the settle period."
  @spec move_mouse(integer(), integer()) :: :ok | {:error, term()}
  def move_mouse(x, y) do
    case platform() do
      :linux ->
        case System.cmd("xdotool", ["mousemove", to_string(x), to_string(y)],
               stderr_to_stdout: true
             ) do
          {_, 0} ->
            Process.sleep(@move_settle_ms)
            :ok

          {err, code} ->
            {:error, {:xdotool_mousemove_failed, code, err}}
        end

      :darwin ->
        # Use cliclick or a custom Swift helper on macOS
        darwin_move_mouse(x, y)

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  defp darwin_move_mouse(x, y) do
    case System.cmd("cliclick", ["m:#{x},#{y}"], stderr_to_stdout: true) do
      {_, 0} ->
        Process.sleep(@move_settle_ms)
        :ok

      {err, code} ->
        {:error, {:cliclick_failed, code, err}}
    end
  end

  @doc """
  Move to (x, y) and click.

  `button` is `:left`, `:right`, or `:middle`.
  `count` is 1, 2, or 3 (for single, double, triple click).
  `modifiers` is an optional list of modifier key names (e.g. `["ctrl"]`).
  """
  @spec click(integer(), integer(), button(), 1 | 2 | 3, list(String.t())) ::
          :ok | {:error, term()}
  def click(x, y, button \\ :left, count \\ 1, modifiers \\ []) do
    with :ok <- move_mouse(x, y) do
      case platform() do
        :linux -> linux_click(button, count, modifiers)
        :darwin -> darwin_click(button, count, modifiers)
        other -> {:error, {:unsupported_platform, other}}
      end
    end
  end

  defp linux_click(button, count, modifiers) do
    btn_num =
      case button do
        :left -> "1"
        :middle -> "2"
        :right -> "3"
      end

    # Hold modifier keys, click, release modifiers
    with :ok <- press_modifiers_linux(modifiers) do
      repeat_args = if count > 1, do: ["--repeat", to_string(count), "--repeat-delay", "100"], else: []
      args = ["click", "--clearmodifiers"] ++ repeat_args ++ [btn_num]

      result =
        case System.cmd("xdotool", args, stderr_to_stdout: true) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:xdotool_click_failed, code, err}}
        end

      release_modifiers_linux(modifiers)
      result
    end
  end

  defp press_modifiers_linux([]), do: :ok

  defp press_modifiers_linux(mods) do
    mod_keys = Enum.map_join(mods, " ", &xdotool_modifier_key/1)

    case System.cmd("xdotool", ["keydown"] ++ String.split(mod_keys), stderr_to_stdout: true) do
      {_, 0} -> :ok
      {err, code} -> {:error, {:modifier_press_failed, code, err}}
    end
  end

  defp release_modifiers_linux([]), do: :ok

  defp release_modifiers_linux(mods) do
    mod_keys = Enum.map_join(mods, " ", &xdotool_modifier_key/1)
    System.cmd("xdotool", ["keyup"] ++ String.split(mod_keys), stderr_to_stdout: true)
    :ok
  end

  defp darwin_click(button, count, _modifiers) do
    btn_flag =
      case button do
        :left -> "c"
        :right -> "rc"
        :middle -> "mc"
      end

    # cliclick handles double/triple click via dc: / tc: prefixes
    action =
      case count do
        1 -> btn_flag
        2 -> "d#{btn_flag}"
        3 -> "t#{btn_flag}"
      end

    # cliclick format: "<action>:<x>,<y>" — but we already moved so just click at current
    case System.cmd("cliclick", ["#{action}:."], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {err, code} -> {:error, {:cliclick_click_failed, code, err}}
    end
  end

  @doc "Press and hold the left mouse button."
  @spec mouse_down() :: :ok | {:error, term()}
  def mouse_down do
    case platform() do
      :linux ->
        case System.cmd("xdotool", ["mousedown", "1"], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:xdotool_mousedown_failed, code, err}}
        end

      :darwin ->
        case System.cmd("cliclick", ["dd:."], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:cliclick_failed, code, err}}
        end

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  @doc "Release the left mouse button."
  @spec mouse_up() :: :ok | {:error, term()}
  def mouse_up do
    case platform() do
      :linux ->
        case System.cmd("xdotool", ["mouseup", "1"], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:xdotool_mouseup_failed, code, err}}
        end

      :darwin ->
        case System.cmd("cliclick", ["du:."], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:cliclick_failed, code, err}}
        end

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  @doc "Return the current cursor position."
  @spec get_cursor_position() :: {:ok, point()} | {:error, term()}
  def get_cursor_position do
    case platform() do
      :linux ->
        case System.cmd("xdotool", ["getmouselocation", "--shell"], stderr_to_stdout: true) do
          {output, 0} ->
            x = parse_shell_var(output, "X")
            y = parse_shell_var(output, "Y")

            if x && y do
              {:ok, %{x: x, y: y}}
            else
              {:error, :parse_failed}
            end

          {err, code} ->
            {:error, {:xdotool_failed, code, err}}
        end

      :darwin ->
        case System.cmd("cliclick", ["p:."], stderr_to_stdout: true) do
          {output, 0} ->
            case String.split(String.trim(output), ",") do
              [x_str, y_str] ->
                {:ok, %{x: String.to_integer(x_str), y: String.to_integer(y_str)}}

              _ ->
                {:error, :parse_failed}
            end

          {err, code} ->
            {:error, {:cliclick_failed, code, err}}
        end

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  @doc """
  Drag from `from` (or current position if `nil`) to `to`.

  Presses the left mouse button, moves to the target, then releases.
  A brief sleep after press gives the OS time to register the button state
  before the move begins.
  """
  @spec drag(point() | nil, point()) :: :ok | {:error, term()}
  def drag(from, to) do
    with :ok <- if(from, do: move_mouse(from.x, from.y), else: :ok),
         :ok <- mouse_down() do
      Process.sleep(@move_settle_ms)

      result = move_mouse(to.x, to.y)
      :ok = mouse_up()
      result
    end
  end

  @doc "Scroll at (x, y) by (dx, dy) ticks."
  @spec scroll(integer(), integer(), integer(), integer()) :: :ok | {:error, term()}
  def scroll(x, y, dx, dy) do
    with :ok <- move_mouse(x, y) do
      case platform() do
        :linux ->
          # xdotool: button 4=scroll-up, 5=scroll-down, 6=left, 7=right
          v_result = if dy != 0, do: xdotool_scroll_vertical(dy), else: :ok
          h_result = if dx != 0, do: xdotool_scroll_horizontal(dx), else: :ok

          case {v_result, h_result} do
            {:ok, :ok} -> :ok
            {{:error, r}, _} -> {:error, r}
            {_, {:error, r}} -> {:error, r}
          end

        :darwin ->
          darwin_scroll(dx, dy)

        other ->
          {:error, {:unsupported_platform, other}}
      end
    end
  end

  defp xdotool_scroll_vertical(dy) do
    btn = if dy > 0, do: "4", else: "5"
    ticks = abs(dy)
    args = ["click", "--repeat", to_string(ticks), "--repeat-delay", "50", btn]

    case System.cmd("xdotool", args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {err, code} -> {:error, {:xdotool_scroll_failed, code, err}}
    end
  end

  defp xdotool_scroll_horizontal(dx) do
    btn = if dx > 0, do: "7", else: "6"
    ticks = abs(dx)
    args = ["click", "--repeat", to_string(ticks), "--repeat-delay", "50", btn]

    case System.cmd("xdotool", args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {err, code} -> {:error, {:xdotool_scroll_failed, code, err}}
    end
  end

  defp darwin_scroll(dx, dy) do
    # Use osascript to scroll by the requested number of ticks.
    # Positive dy = scroll down (content moves up); positive dx = scroll right.
    v_result =
      if dy != 0 do
        direction = if dy > 0, do: "down", else: "up"
        ticks = abs(dy)

        Enum.reduce_while(1..ticks, :ok, fn _, _ ->
          case System.cmd(
                 "osascript",
                 ["-e", "tell application \"System Events\" to scroll \"#{direction}\""],
                 stderr_to_stdout: true
               ) do
            {_, 0} -> {:cont, :ok}
            {err, code} -> {:halt, {:error, {:scroll_failed, code, err}}}
          end
        end)
      else
        :ok
      end

    h_result =
      if dx != 0 && v_result == :ok do
        direction = if dx > 0, do: "right", else: "left"
        ticks = abs(dx)

        Enum.reduce_while(1..ticks, :ok, fn _, _ ->
          case System.cmd(
                 "osascript",
                 ["-e", "tell application \"System Events\" to scroll \"#{direction}\""],
                 stderr_to_stdout: true
               ) do
            {_, 0} -> {:cont, :ok}
            {err, code} -> {:halt, {:error, {:scroll_failed, code, err}}}
          end
        end)
      else
        :ok
      end

    case {v_result, h_result} do
      {:ok, :ok} -> :ok
      {{:error, r}, _} -> {:error, r}
      {_, {:error, r}} -> {:error, r}
    end
  end

  # ---------------------------------------------------------------------------
  # App management
  # ---------------------------------------------------------------------------

  @doc "Get the currently focused application name."
  @spec get_frontmost_app() :: {:ok, String.t() | nil} | {:error, term()}
  def get_frontmost_app do
    case platform() do
      :linux ->
        case System.cmd("xdotool", ["getactivewindow", "getwindowname"],
               stderr_to_stdout: true
             ) do
          {name, 0} -> {:ok, String.trim(name)}
          _ -> {:ok, nil}
        end

      :darwin ->
        script =
          "tell application \"System Events\" to name of first application process whose frontmost is true"

        case System.cmd("osascript", ["-e", script], stderr_to_stdout: true) do
          {name, 0} -> {:ok, String.trim(name)}
          _ -> {:ok, nil}
        end

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  @doc "Open an application by name or bundle ID."
  @spec open_app(String.t()) :: :ok | {:error, term()}
  def open_app(app_name) do
    case platform() do
      :linux ->
        # Spawn in a Task to avoid blocking; avoids shell injection by not
        # using bash -c with string interpolation.
        Task.start(fn ->
          System.cmd("xdg-open", [app_name], stderr_to_stdout: true)
        end)

        :ok

      :darwin ->
        case System.cmd("open", ["-a", app_name], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {err, code} -> {:error, {:open_app_failed, code, err}}
        end

      other ->
        {:error, {:unsupported_platform, other}}
    end
  end

  # ---------------------------------------------------------------------------
  # Private key helpers
  # ---------------------------------------------------------------------------

  # Convert "ctrl+shift+a" notation to xdotool format "ctrl+shift+a"
  # (xdotool uses the same + notation so this is mostly a passthrough)
  defp xdotool_key_name(sequence) do
    sequence
    |> String.replace("cmd", "super")
    |> String.replace("command", "super")
    |> String.replace("win", "super")
    |> String.replace("opt", "alt")
    |> String.replace("option", "alt")
    |> String.replace("esc", "Escape")
    |> String.replace("backspace", "BackSpace")
    |> String.replace("enter", "Return")
    |> String.replace("return", "Return")
    |> String.replace("del", "Delete")
    |> String.replace("ins", "Insert")
    |> String.replace("pgup", "Prior")
    |> String.replace("pgdn", "Next")
  end

  defp xdotool_modifier_key("ctrl"), do: "ctrl"
  defp xdotool_modifier_key("control"), do: "ctrl"
  defp xdotool_modifier_key("shift"), do: "shift"
  defp xdotool_modifier_key("alt"), do: "alt"
  defp xdotool_modifier_key("super"), do: "super"
  defp xdotool_modifier_key("cmd"), do: "super"
  defp xdotool_modifier_key(other), do: other

  defp applescript_key_code(key) do
    # Basic key code mapping for AppleScript. For a full table, see:
    # https://eastmanreference.com/complete-list-of-applescript-key-codes
    Map.get(
      %{
        "a" => 0, "b" => 11, "c" => 8, "d" => 2, "e" => 14,
        "f" => 3, "g" => 5, "h" => 4, "i" => 34, "j" => 38,
        "k" => 40, "l" => 37, "m" => 46, "n" => 45, "o" => 31,
        "p" => 35, "q" => 12, "r" => 15, "s" => 1, "t" => 17,
        "u" => 32, "v" => 9, "w" => 13, "x" => 7, "y" => 16,
        "z" => 6, "space" => 49, "return" => 36, "enter" => 76,
        "escape" => 53, "esc" => 53, "backspace" => 51, "delete" => 51,
        "tab" => 48, "up" => 126, "down" => 125, "left" => 123, "right" => 124
      },
      String.downcase(key),
      0
    )
  end

  @valid_modifiers %{
    "shift" => "shift down",
    "control" => "control down",
    "ctrl" => "control down",
    "alt" => "option down",
    "option" => "option down",
    "command" => "command down",
    "cmd" => "command down",
    "meta" => "command down"
  }

  defp applescript_modifier(key) do
    case Map.fetch(@valid_modifiers, key) do
      {:ok, modifier} ->
        modifier

      :error ->
        raise ArgumentError, "Unknown modifier key: #{inspect(key)}"
    end
  end

  defp parse_shell_var(output, var_name) do
    case Regex.run(~r/#{var_name}=(\d+)/, output, capture: :all_but_first) do
      [val] -> String.to_integer(val)
      _ -> nil
    end
  end
end
