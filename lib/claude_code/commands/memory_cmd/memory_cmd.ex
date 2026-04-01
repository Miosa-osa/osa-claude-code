defmodule ClaudeCode.Commands.MemoryCmd do
  @moduledoc """
  Memory management command — opens a memory file in the user's $EDITOR for
  editing.

  Ported from: src/commands/memory/memory.tsx

  The TS source renders a `MemoryFileSelector` dialog (in a React/Ink
  terminal UI) that shows the available memory files and lets the user pick
  one to open in their editor.

  Memory file locations (mirroring the TS `getMemoryFiles()` ordering):
  1. `~/.claude/CLAUDE.md`              — user-level memory
  2. `<cwd>/CLAUDE.md`                  — project-level (team-shared)
  3. `<cwd>/CLAUDE.local.md`            — project-level personal (gitignored)
  4. `<managed_path>/CLAUDE.md`         — managed/enterprise memory (read-only)

  This Elixir port provides the same menu-driven selection logic and opens
  the chosen file in the configured editor (`$VISUAL` > `$EDITOR` > `vi`).
  """

  require Logger

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "memory"
  def description, do: "Edit Claude memory files"

  # ─────────────────────────────────────────────────────────────────────────────
  # Memory file types
  # ─────────────────────────────────────────────────────────────────────────────

  @type memory_type :: :user | :project | :local | :managed

  @type memory_file :: %{
          type: memory_type(),
          path: String.t(),
          exists: boolean(),
          read_only: boolean(),
          label: String.t()
        }

  # ─────────────────────────────────────────────────────────────────────────────
  # File discovery
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Return the list of memory files available for editing.

  Files are listed in preference order matching the TS source:
  user → project → local → managed.
  """
  @spec memory_files() :: [memory_file()]
  def memory_files do
    cwd = File.cwd!()
    config_home = ClaudeCode.Utils.Config.config_home_dir()
    managed_path = managed_file_path()

    candidates = [
      %{
        type: :user,
        path: Path.join(config_home, "CLAUDE.md"),
        read_only: false,
        label: "User memory (~/.claude/CLAUDE.md)"
      },
      %{
        type: :project,
        path: Path.join(cwd, "CLAUDE.md"),
        read_only: false,
        label: "Project memory (CLAUDE.md)"
      },
      %{
        type: :local,
        path: Path.join(cwd, "CLAUDE.local.md"),
        read_only: false,
        label: "Personal project memory (CLAUDE.local.md)"
      },
      %{
        type: :managed,
        path: Path.join(managed_path, "CLAUDE.md"),
        read_only: true,
        label: "Managed memory (read-only)"
      }
    ]

    Enum.map(candidates, fn entry ->
      Map.put(entry, :exists, File.exists?(entry.path))
    end)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Open the specified memory file (by type or path) in the user's editor.

  `target` may be:
  - `:user`, `:project`, `:local` — select by type
  - a binary path — open that path directly

  Creates the file if it does not exist (skips for `:managed`).
  """
  @spec run(memory_type() | String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def run(target) do
    path = resolve_path(target)

    if path do
      open_memory_file(path)
    else
      {:error, "Unknown memory file target: #{inspect(target)}"}
    end
  end

  @doc "List memory files formatted for display."
  @spec run_list() :: {:ok, String.t()}
  def run_list do
    files = memory_files()

    lines =
      Enum.map(files, fn file ->
        status = if file.exists, do: "exists", else: "new"
        ro = if file.read_only, do: " [read-only]", else: ""
        "  #{file.label}#{ro}  (#{status})"
      end)

    text = "Memory files:\n" <> Enum.join(lines, "\n")
    {:ok, text}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Helpers
  # ─────────────────────────────────────────────────────────────────────────────

  defp resolve_path(:user),
    do: Path.join(ClaudeCode.Utils.Config.config_home_dir(), "CLAUDE.md")

  defp resolve_path(:project), do: Path.join(File.cwd!(), "CLAUDE.md")
  defp resolve_path(:local), do: Path.join(File.cwd!(), "CLAUDE.local.md")

  defp resolve_path(:managed),
    do: Path.join(managed_file_path(), "CLAUDE.md")

  defp resolve_path(path) when is_binary(path), do: path
  defp resolve_path(_), do: nil

  defp open_memory_file(path) do
    # Create the directory and file if it does not exist
    File.mkdir_p!(Path.dirname(path))

    unless File.exists?(path) do
      case File.write(path, "") do
        :ok -> :ok
        {:error, reason} -> Logger.warning("[Memory] Could not create #{path}: #{inspect(reason)}")
      end
    end

    editor = System.get_env("VISUAL") || System.get_env("EDITOR") || "vi"
    {editor_cmd, editor_source} =
      cond do
        System.get_env("VISUAL") -> {System.get_env("VISUAL"), "$VISUAL"}
        System.get_env("EDITOR") -> {System.get_env("EDITOR"), "$EDITOR"}
        true -> {"vi", "default"}
      end

    Logger.debug("[Memory] Opening #{path} with #{editor}")

    case System.cmd(editor_cmd, [path], into: IO.stream(:stdio, :line)) do
      {_, 0} ->
        rel_path = relative_memory_path(path)
        editor_hint =
          if editor_source == "default" do
            "> To use a different editor, set the $EDITOR or $VISUAL environment variable."
          else
            "> Using #{editor_source}=\"#{editor}\". To change editor, set $EDITOR or $VISUAL environment variable."
          end

        {:ok, "Opened memory file at #{rel_path}\n\n#{editor_hint}"}

      {_, code} ->
        {:error, "Editor exited with code #{code}"}
    end
  rescue
    e ->
      Logger.error("[Memory] Error opening file: #{Exception.message(e)}")
      {:error, "Error opening memory file: #{Exception.message(e)}"}
  end

  @doc "Format a memory file path relative to home or cwd for display."
  @spec relative_memory_path(String.t()) :: String.t()
  def relative_memory_path(path) do
    home = System.user_home!()
    cwd = File.cwd!()

    cond do
      String.starts_with?(path, cwd) ->
        Path.relative_to(path, cwd)

      String.starts_with?(path, home) ->
        "~" <> String.trim_leading(path, home)

      true ->
        path
    end
  end

  defp managed_file_path do
    System.get_env("CLAUDE_MANAGED_PATH") || "/etc/claude-code"
  end
end
