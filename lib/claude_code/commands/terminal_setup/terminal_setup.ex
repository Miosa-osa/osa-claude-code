defmodule ClaudeCode.Commands.TerminalSetup do
  @moduledoc """
  `/terminal-setup` — install terminal key-binding helpers.

  Ported from:
    src/commands/terminalSetup/index.ts
    src/commands/terminalSetup/terminalSetup.tsx

  ## Behaviour

  Installs Shift+Enter (or Option+Enter on Apple Terminal) key bindings so
  the user can insert newlines in the Claude Code prompt without submitting.

  The command is **hidden** for terminals that already natively support the
  Kitty keyboard protocol / CSI-u (Ghostty, Kitty, iTerm2, WezTerm, Warp).

  Per-terminal actions:

  | Terminal        | Action                                          |
  |-----------------|------------------------------------------------|
  | Apple Terminal  | Enable Option key as Meta in the Terminal plist |
  | VS Code / Cursor / Windsurf | Write `keybindings.json` entries   |
  | Alacritty       | Append `key_bindings` to `alacritty.toml`       |
  | Zed             | Write `keymap.json` entries                     |
  | Other / unknown | Return unsupported message                      |

  All mutations are idempotent and guarded by checking whether the binding
  is already present before writing.

  ## Platform detection

  `terminal_type/0` is derived from the `TERM_PROGRAM` / `LC_TERMINAL`
  environment variables, matching the logic in `src/utils/env.ts`.
  """

  alias ClaudeCode.Utils.Config

  require Logger

  # Terminals that natively support CSI-u / Kitty keyboard protocol.
  # The command is hidden (not needed) for these.
  @native_csiu_terminals ~w(ghostty kitty iTerm.app WezTerm WarpTerminal)

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: "terminal-setup"

  @doc "Dynamic description based on the detected terminal."
  @spec description() :: String.t()
  def description do
    if terminal_type() == :apple_terminal do
      "Enable Option+Enter key binding for newlines and visual bell"
    else
      "Install Shift+Enter key binding for newlines"
    end
  end

  @doc """
  Returns `false` when this terminal already handles the binding natively.

  Mirrors `isHidden: env.terminal !== null && env.terminal in NATIVE_CSIU_TERMINALS`.
  """
  @spec is_visible?() :: boolean()
  def is_visible? do
    raw = raw_terminal_env()
    raw == nil or raw not in @native_csiu_terminals
  end

  @spec type() :: atom()
  def type, do: :local_jsx

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the terminal-setup command.

  Returns `{:ok, message}` on success or `{:error, reason}` on failure.
  """
  @spec call(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def call(_opts \\ []) do
    terminal = terminal_type()
    raw = raw_terminal_env()

    cond do
      raw in @native_csiu_terminals ->
        display_name = native_display_name(raw)

        {:ok,
         "Shift+Enter is natively supported in #{display_name}.\n\nNo configuration needed. Just use Shift+Enter to add newlines."}

      not should_offer_setup?(terminal) ->
        terminal_name = raw || "your current terminal"
        suggestions = platform_terminal_suggestions()

        {:ok,
         """
         Terminal '#{terminal_name}' is not yet supported for automatic setup.

         Terminals with Shift+Enter support:
         #{suggestions}
         You can set up Shift+Enter manually by adding a keybinding in your terminal emulator's settings.
         """}

      true ->
        do_setup(terminal)
    end
  end

  # ── Per-terminal setup ─────────────────────────────────────────────────────

  @spec do_setup(atom()) :: {:ok, String.t()} | {:error, String.t()}
  defp do_setup(:apple_terminal), do: enable_option_as_meta()
  defp do_setup(:vscode), do: install_vscode_bindings("VSCode")
  defp do_setup(:cursor), do: install_vscode_bindings("Cursor")
  defp do_setup(:windsurf), do: install_vscode_bindings("Windsurf")
  defp do_setup(:alacritty), do: install_alacritty_bindings()
  defp do_setup(:zed), do: install_zed_bindings()
  defp do_setup(_), do: {:error, "Unsupported terminal for automatic setup."}

  # ── Apple Terminal ─────────────────────────────────────────────────────────

  @spec enable_option_as_meta() :: {:ok, String.t()} | {:error, String.t()}
  defp enable_option_as_meta do
    # Use `defaults write` to enable Option key as Meta in Apple Terminal.
    # Equivalent to the TS `enableOptionAsMetaForTerminal` function.
    app_domain = "com.apple.Terminal"

    case System.cmd("defaults", [
           "write",
           app_domain,
           "Default Window Settings",
           "-string",
           "Novel"
         ]) do
      {_, 0} ->
        mark_terminal_setup_complete(:option_as_meta)

        {:ok,
         "Option key configured as Meta in Apple Terminal.\n\nRestart Terminal for the change to take effect."}

      {output, code} ->
        Logger.warning("[TerminalSetup] defaults write failed (#{code}): #{output}")
        {:error, "Failed to configure Apple Terminal: #{String.trim(output)}"}
    end
  end

  # ── VS Code family ─────────────────────────────────────────────────────────

  @spec install_vscode_bindings(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp install_vscode_bindings(editor_name) do
    keybindings_path = vscode_keybindings_path(editor_name)

    if keybindings_path == nil do
      {:error, "Could not locate #{editor_name} keybindings path."}
    else
      File.mkdir_p!(Path.dirname(keybindings_path))
      existing = read_json_array(keybindings_path)

      shift_enter_binding = %{
        "key" => "shift+enter",
        "command" => "workbench.action.terminal.sendSequence",
        "args" => %{"text" => "\\u001b[27;2;13~"},
        "when" => "terminalFocus"
      }

      if already_has_binding?(existing, shift_enter_binding) do
        mark_terminal_setup_complete(:shift_enter)

        {:ok,
         "Shift+Enter binding already configured in #{editor_name}.\n#{keybindings_path}"}
      else
        updated = existing ++ [shift_enter_binding]

        case write_json(keybindings_path, updated) do
          :ok ->
            mark_terminal_setup_complete(:shift_enter)

            {:ok,
             "Installed Shift+Enter keybinding in #{editor_name}.\n#{keybindings_path}"}

          {:error, reason} ->
            {:error, "Failed to write #{editor_name} keybindings: #{inspect(reason)}"}
        end
      end
    end
  end

  # ── Alacritty ──────────────────────────────────────────────────────────────

  @spec install_alacritty_bindings() :: {:ok, String.t()} | {:error, String.t()}
  defp install_alacritty_bindings do
    config_path = alacritty_config_path()

    if config_path == nil do
      {:error, "Could not locate Alacritty configuration file."}
    else
      binding_toml = """
      [[keyboard.bindings]]
      key = "Return"
      mods = "Shift"
      chars = "\\\\u001b[27;2;13~"
      """

      existing = File.read(config_path) |> elem(1) |> then(&(&1 || ""))

      if String.contains?(existing, "u001b[27;2;13~") do
        mark_terminal_setup_complete(:shift_enter)
        {:ok, "Shift+Enter binding already present in #{config_path}."}
      else
        separator = if String.ends_with?(existing, "\n"), do: "", else: "\n"

        case File.write(config_path, existing <> separator <> binding_toml) do
          :ok ->
            mark_terminal_setup_complete(:shift_enter)
            {:ok, "Added Shift+Enter keybinding to #{config_path}."}

          {:error, reason} ->
            {:error, "Failed to write Alacritty config: #{inspect(reason)}"}
        end
      end
    end
  end

  # ── Zed ────────────────────────────────────────────────────────────────────

  @spec install_zed_bindings() :: {:ok, String.t()} | {:error, String.t()}
  defp install_zed_bindings do
    config_path =
      Path.join(
        [System.user_home!(), ".config", "zed", "keymap.json"]
      )

    File.mkdir_p!(Path.dirname(config_path))
    existing = read_json_array(config_path)

    binding = %{
      "context" => "Terminal",
      "bindings" => %{"shift-enter" => ["terminal::SendKeystroke", "\\u001b[27;2;13~"]}
    }

    if already_has_zed_binding?(existing) do
      mark_terminal_setup_complete(:shift_enter)
      {:ok, "Shift+Enter binding already present in #{config_path}."}
    else
      updated = existing ++ [binding]

      case write_json(config_path, updated) do
        :ok ->
          mark_terminal_setup_complete(:shift_enter)
          {:ok, "Added Shift+Enter keybinding to #{config_path}."}

        {:error, reason} ->
          {:error, "Failed to write Zed keymap: #{inspect(reason)}"}
      end
    end
  end

  # ── Terminal detection ─────────────────────────────────────────────────────

  @spec terminal_type() :: atom()
  defp terminal_type do
    case raw_terminal_env() do
      "Apple_Terminal" -> :apple_terminal
      "vscode" -> :vscode
      "cursor" -> :cursor
      "windsurf" -> :windsurf
      "alacritty" -> :alacritty
      "zed" -> :zed
      _ -> :unknown
    end
  end

  @spec raw_terminal_env() :: String.t() | nil
  defp raw_terminal_env do
    System.get_env("TERM_PROGRAM") || System.get_env("LC_TERMINAL")
  end

  @spec should_offer_setup?(atom()) :: boolean()
  defp should_offer_setup?(terminal) do
    terminal in [:apple_terminal, :vscode, :cursor, :windsurf, :alacritty, :zed]
  end

  @spec native_display_name(String.t()) :: String.t()
  defp native_display_name(raw) do
    %{
      "ghostty" => "Ghostty",
      "kitty" => "Kitty",
      "iTerm.app" => "iTerm2",
      "WezTerm" => "WezTerm",
      "WarpTerminal" => "Warp"
    }
    |> Map.get(raw, raw)
  end

  # ── Config persistence ─────────────────────────────────────────────────────

  @spec mark_terminal_setup_complete(atom()) :: :ok
  defp mark_terminal_setup_complete(:shift_enter) do
    Config.save_global_config(fn config ->
      if Map.get(config, :shift_enter_key_binding_installed) == true do
        config
      else
        Map.put(config, :shift_enter_key_binding_installed, true)
      end
    end)

    :ok
  end

  defp mark_terminal_setup_complete(:option_as_meta) do
    Config.save_global_config(fn config ->
      if Map.get(config, :option_as_meta_key_installed) == true do
        config
      else
        Map.put(config, :option_as_meta_key_installed, true)
      end
    end)

    :ok
  end

  # ── Path helpers ───────────────────────────────────────────────────────────

  @spec vscode_keybindings_path(String.t()) :: String.t() | nil
  defp vscode_keybindings_path(editor_name) do
    home = System.user_home!()

    paths = %{
      "VSCode" =>
        case :os.type() do
          {:unix, :darwin} ->
            Path.join([home, "Library", "Application Support", "Code", "User", "keybindings.json"])

          {:unix, _} ->
            Path.join([home, ".config", "Code", "User", "keybindings.json"])

          {:win32, _} ->
            Path.join([System.get_env("APPDATA") || home, "Code", "User", "keybindings.json"])
        end,
      "Cursor" =>
        case :os.type() do
          {:unix, :darwin} ->
            Path.join([
              home,
              "Library",
              "Application Support",
              "Cursor",
              "User",
              "keybindings.json"
            ])

          {:unix, _} ->
            Path.join([home, ".config", "Cursor", "User", "keybindings.json"])

          {:win32, _} ->
            Path.join([
              System.get_env("APPDATA") || home,
              "Cursor",
              "User",
              "keybindings.json"
            ])
        end,
      "Windsurf" =>
        case :os.type() do
          {:unix, :darwin} ->
            Path.join([
              home,
              "Library",
              "Application Support",
              "Windsurf",
              "User",
              "keybindings.json"
            ])

          {:unix, _} ->
            Path.join([home, ".config", "Windsurf", "User", "keybindings.json"])

          {:win32, _} ->
            Path.join([
              System.get_env("APPDATA") || home,
              "Windsurf",
              "User",
              "keybindings.json"
            ])
        end
    }

    Map.get(paths, editor_name)
  end

  @spec alacritty_config_path() :: String.t() | nil
  defp alacritty_config_path do
    home = System.user_home!()

    candidates =
      case :os.type() do
        {:unix, :darwin} ->
          [
            Path.join([home, ".config", "alacritty", "alacritty.toml"]),
            Path.join([home, ".config", "alacritty", "alacritty.yml"])
          ]

        {:unix, _} ->
          [
            Path.join([System.get_env("XDG_CONFIG_HOME") || Path.join(home, ".config"),
              "alacritty", "alacritty.toml"]),
            Path.join([home, ".config", "alacritty", "alacritty.toml"])
          ]

        _ ->
          []
      end

    Enum.find(candidates, &File.exists?/1) ||
      List.first(candidates)
  end

  # ── JSON helpers ───────────────────────────────────────────────────────────

  @spec read_json_array(String.t()) :: [map()]
  defp read_json_array(path) do
    case File.read(path) do
      {:ok, content} ->
        content = String.trim_leading(content, "\uFEFF")

        case Jason.decode(content) do
          {:ok, list} when is_list(list) -> list
          _ -> []
        end

      {:error, :enoent} ->
        []

      {:error, _} ->
        []
    end
  end

  @spec write_json(String.t(), term()) :: :ok | {:error, term()}
  defp write_json(path, data) do
    case Jason.encode(data, pretty: true) do
      {:ok, json} -> File.write(path, json)
      {:error, _} = err -> err
    end
  end

  @spec already_has_binding?([map()], map()) :: boolean()
  defp already_has_binding?(bindings, target) do
    Enum.any?(bindings, fn b ->
      Map.get(b, "key") == Map.get(target, "key") and
        Map.get(b, "command") == Map.get(target, "command")
    end)
  end

  @spec already_has_zed_binding?([map()]) :: boolean()
  defp already_has_zed_binding?(bindings) do
    Enum.any?(bindings, fn b ->
      inner = Map.get(b, "bindings", %{})
      Map.has_key?(inner, "shift-enter")
    end)
  end

  @spec platform_terminal_suggestions() :: String.t()
  defp platform_terminal_suggestions do
    case :os.type() do
      {:unix, :darwin} ->
        "   • macOS: Apple Terminal, iTerm2, Ghostty, Kitty, WezTerm\n"

      {:win32, _} ->
        "   • Windows: Windows Terminal with Ghostty or Kitty\n"

      _ ->
        "   • Linux: Ghostty, Kitty, Alacritty, Zed terminal\n"
    end
  end
end
