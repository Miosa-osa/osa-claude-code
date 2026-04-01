defmodule ClaudeCode.Tools.Agent.Memory do
  @moduledoc """
  Persistent agent memory path helpers.

  Ported from: src/tools/AgentTool/agentMemory.ts

  Agent memory is stored under three scopes:

  | Scope | Location | Notes |
  |-------|----------|-------|
  | `:user` | `~/.claude/agent-memory/<agent_type>/` | Shared across all projects |
  | `:project` | `<cwd>/.claude/agent-memory/<agent_type>/` | Project-specific, checked into VCS |
  | `:local` | `<cwd>/.claude/agent-memory-local/<agent_type>/` | Project-specific, NOT in VCS |

  When the `CLAUDE_CODE_REMOTE_MEMORY_DIR` environment variable is set,
  the `:local` scope is redirected to a network mount with project
  namespacing (e.g. for remote CCR environments).

  ## Agent type sanitisation

  Plugin-namespaced agent types (e.g. `my-plugin:my-agent`) contain a colon
  which is an invalid path character on Windows.  All colons are replaced
  with dashes before constructing directory paths.

  ## MEMORY.md entrypoint

  Each scope directory contains a `MEMORY.md` file which the agent reads and
  updates to persist knowledge between invocations.  See `entrypoint/2`.
  """

  @type scope :: :user | :project | :local

  # ── Public API ──────────────────────────────────────────────────────────

  @doc """
  Return the memory directory for `agent_type` in `scope`.

  The returned path always ends with a directory separator so callers can
  use `Path.join/2` without worrying about trailing slashes.
  """
  @spec dir(String.t(), scope()) :: String.t()
  def dir(agent_type, scope) do
    dir_name = sanitize_agent_type(agent_type)

    case scope do
      :user ->
        Path.join([memory_base_dir(), "agent-memory", dir_name]) <> "/"

      :project ->
        Path.join([cwd(), ".claude", "agent-memory", dir_name]) <> "/"

      :local ->
        local_memory_dir(dir_name)
    end
  end

  @doc """
  Return the full path to `MEMORY.md` for `agent_type` in `scope`.
  """
  @spec entrypoint(String.t(), scope()) :: String.t()
  def entrypoint(agent_type, scope) do
    Path.join(dir(agent_type, scope), "MEMORY.md")
  end

  @doc """
  Return `true` when `absolute_path` is within any agent memory directory
  (any scope).

  Paths are normalised before comparison to prevent `..` traversal bypasses.
  """
  @spec agent_memory_path?(String.t()) :: boolean()
  def agent_memory_path?(absolute_path) do
    normalized = Path.expand(absolute_path)
    base = memory_base_dir()
    cwd_dir = cwd()

    cond do
      # User scope: under <memory_base>/agent-memory/
      String.starts_with?(normalized, Path.join(base, "agent-memory") <> "/") ->
        true

      # Project scope: under <cwd>/.claude/agent-memory/
      String.starts_with?(normalized, Path.join([cwd_dir, ".claude", "agent-memory"]) <> "/") ->
        true

      # Local scope: depends on CLAUDE_CODE_REMOTE_MEMORY_DIR
      remote_dir = System.get_env("CLAUDE_CODE_REMOTE_MEMORY_DIR") ->
        String.contains?(normalized, "/agent-memory-local/") and
          String.starts_with?(normalized, Path.join(remote_dir, "projects") <> "/")

      # Local scope (cwd-based)
      true ->
        String.starts_with?(
          normalized,
          Path.join([cwd_dir, ".claude", "agent-memory-local"]) <> "/"
        )
    end
  end

  @doc """
  Return a human-readable display string for `scope`.
  """
  @spec scope_display(scope() | nil) :: String.t()
  def scope_display(:user), do: "User (#{Path.join(memory_base_dir(), "agent-memory")}/)"
  def scope_display(:project), do: "Project (.claude/agent-memory/)"
  def scope_display(:local), do: "Local (#{local_memory_dir("...")})"
  def scope_display(nil), do: "None"

  @doc """
  Build the content for the system-prompt section that loads agent memory.

  Creates the memory directory if it does not exist yet (fire-and-forget;
  the agent will not write until after the first API round-trip).

  `agent_type` is the agent's type name.
  `scope` is one of `:user`, `:project`, or `:local`.
  """
  @spec load_prompt(String.t(), scope()) :: String.t()
  def load_prompt(agent_type, scope) do
    scope_note =
      case scope do
        :user ->
          "Since this memory is user-scope, keep learnings general since they apply across all projects"

        :project ->
          "Since this memory is project-scope and shared with your team via version control, " <>
            "tailor your memories to this project"

        :local ->
          "Since this memory is local-scope (not checked into version control), " <>
            "tailor your memories to this project and machine"
      end

    memory_dir = dir(agent_type, scope)

    # Ensure the directory exists (non-blocking — write will create it if missed).
    Task.start(fn ->
      File.mkdir_p(memory_dir)
    end)

    extra_guidelines =
      case System.get_env("CLAUDE_COWORK_MEMORY_EXTRA_GUIDELINES") do
        nil -> [scope_note]
        "" -> [scope_note]
        g -> [scope_note, g]
      end

    build_memory_prompt("Persistent Agent Memory", memory_dir, extra_guidelines)
  end

  # ── Private ─────────────────────────────────────────────────────────────

  # Sanitise agent type for filesystem use: replace `:` with `-` (Windows compat).
  defp sanitize_agent_type(agent_type) do
    String.replace(agent_type, ":", "-")
  end

  # Local memory directory — redirected to network mount when env var is set.
  defp local_memory_dir(dir_name) do
    case System.get_env("CLAUDE_CODE_REMOTE_MEMORY_DIR") do
      nil ->
        Path.join([cwd(), ".claude", "agent-memory-local", dir_name]) <> "/"

      remote_dir ->
        project_root = find_canonical_git_root() || cwd()
        sanitized_project = sanitize_path(project_root)

        Path.join([remote_dir, "projects", sanitized_project, "agent-memory-local", dir_name]) <>
          "/"
    end
  end

  # Base directory for user-scoped memory.
  # Prefers `CLAUDE_CODE_CONFIG_HOME` env var, falls back to `~/.claude`.
  defp memory_base_dir do
    case System.get_env("CLAUDE_CODE_CONFIG_HOME") do
      nil -> Path.join(System.user_home!(), ".claude")
      home -> home
    end
  end

  defp cwd do
    case File.cwd() do
      {:ok, dir} -> dir
      {:error, _} -> System.user_home!()
    end
  end

  # Walk up from `path` looking for a `.git` directory (canonical git root).
  defp find_canonical_git_root do
    start = cwd()
    do_find_git_root(start)
  end

  defp do_find_git_root("/"), do: nil

  defp do_find_git_root(dir) do
    if File.exists?(Path.join(dir, ".git")) do
      dir
    else
      do_find_git_root(Path.dirname(dir))
    end
  end

  # Sanitise a path so it can be used as a directory name (replace `/` with `-`).
  defp sanitize_path(path) do
    path
    |> String.trim_leading("/")
    |> String.replace("/", "-")
  end

  # Minimal memory prompt builder.  Mirrors buildMemoryPrompt() from memdir.ts.
  defp build_memory_prompt(display_name, memory_dir, extra_guidelines) do
    memory_file = Path.join(memory_dir, "MEMORY.md")

    content =
      case File.read(memory_file) do
        {:ok, text} -> String.trim(text)
        {:error, _} -> nil
      end

    guidelines =
      extra_guidelines
      |> Enum.map(&"- #{&1}")
      |> Enum.join("\n")

    if content do
      """
      <#{display_name}>
      #{content}

      Guidelines for managing this memory:
      #{guidelines}
      - Update MEMORY.md at the end of your task to capture important learnings.
      </#{display_name}>
      """
    else
      """
      <#{display_name}>
      (No memory yet. This file will be created when you first write to it.)

      Guidelines for managing this memory:
      #{guidelines}
      - Update MEMORY.md at the end of your task to capture important learnings.
      </#{display_name}>
      """
    end
  end
end
