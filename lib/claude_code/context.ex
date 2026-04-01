defmodule ClaudeCode.Context do
  @moduledoc """
  Context assembly — system-prompt and user-context builders.

  Ported from: src/context.ts

  The TS source divides context into two sections that are injected into every
  API request:

  - **system context** — git status, cache-breaker injection (ant-only).
    Cached for the session since git status is a one-time snapshot.

  - **user context** — CLAUDE.md content + today's date.
    Also cached, but invalidated after compaction.

  Both are memoized in the TS source using lodash `memoize`. In this Elixir
  port they are computed once per GenServer state and cached in the process.
  Callers may force a reload by calling `invalidate/0`.

  ## Usage

      {:ok, system_ctx} = ClaudeCode.Context.build_system_context()
      {:ok, user_ctx}   = ClaudeCode.Context.build_user_context()

      # Assemble everything into a single system prompt string
      system_prompt = ClaudeCode.Context.assemble_system_prompt(system_ctx, user_ctx)
  """

  use GenServer

  require Logger

  alias ClaudeCode.Utils.ClaudeMd

  @max_git_status_chars 2_000

  # ─────────────────────────────────────────────────────────────────────────────
  # Types
  # ─────────────────────────────────────────────────────────────────────────────

  @type system_context :: %{
          git_status: String.t() | nil
        }

  @type user_context :: %{
          claude_md: String.t() | nil,
          current_date: String.t()
        }

  # ─────────────────────────────────────────────────────────────────────────────
  # GenServer API
  # ─────────────────────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Assemble the system context (git status, etc.).

  Result is cached until `invalidate/0` is called.
  """
  @spec build_system_context() :: {:ok, system_context()} | {:error, term()}
  def build_system_context do
    GenServer.call(__MODULE__, :system_context, 30_000)
  end

  @doc """
  Assemble the user context (CLAUDE.md content + current date).

  Result is cached until `invalidate/0` is called.
  """
  @spec build_user_context() :: {:ok, user_context()} | {:error, term()}
  def build_user_context do
    GenServer.call(__MODULE__, :user_context, 30_000)
  end

  @doc """
  Compose the fully assembled system-prompt string from pre-built contexts.

  Sections are joined with double newlines to match the TS source layout.
  """
  @spec assemble_system_prompt(system_context(), user_context()) :: String.t()
  def assemble_system_prompt(system_ctx, user_ctx) do
    sections =
      [
        if(user_ctx.claude_md && user_ctx.claude_md != "", do: user_ctx.claude_md),
        if(user_ctx.current_date != "", do: "# currentDate\n#{user_ctx.current_date}"),
        if(system_ctx.git_status, do: "# gitStatus\n#{system_ctx.git_status}")
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(sections, "\n\n")
  end

  @doc """
  Clear all cached context. Called after compaction or when CLAUDE.md changes.
  """
  @spec invalidate() :: :ok
  def invalidate do
    GenServer.cast(__MODULE__, :invalidate)
  end

  @doc """
  Return only the git status string (nil when not a git repo or git is unavailable).
  """
  @spec get_git_status() :: {:ok, String.t() | nil} | {:error, term()}
  def get_git_status do
    GenServer.call(__MODULE__, :git_status, 30_000)
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # GenServer callbacks
  # ─────────────────────────────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    {:ok, %{system_ctx: nil, user_ctx: nil, git_status: :uncached}}
  end

  @impl GenServer
  def handle_call(:system_context, _from, state) do
    case state.system_ctx do
      nil ->
        ctx = compute_system_context(state.git_status)
        git_status = ctx.git_status

        new_state = %{state | system_ctx: ctx, git_status: git_status}
        {:reply, {:ok, ctx}, new_state}

      cached ->
        {:reply, {:ok, cached}, state}
    end
  end

  def handle_call(:user_context, _from, state) do
    case state.user_ctx do
      nil ->
        ctx = compute_user_context()
        {:reply, {:ok, ctx}, %{state | user_ctx: ctx}}

      cached ->
        {:reply, {:ok, cached}, state}
    end
  end

  def handle_call(:git_status, _from, state) do
    status = fetch_git_status()
    {:reply, {:ok, status}, %{state | git_status: status}}
  end

  @impl GenServer
  def handle_cast(:invalidate, _state) do
    {:noreply, %{system_ctx: nil, user_ctx: nil, git_status: :uncached}}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Context builders
  # ─────────────────────────────────────────────────────────────────────────────

  defp compute_system_context(cached_git_status) do
    git_status =
      case cached_git_status do
        :uncached -> fetch_git_status()
        other -> other
      end

    %{git_status: git_status}
  end

  defp compute_user_context do
    claude_md_text =
      case disabled_by_env?() do
        true ->
          nil

        false ->
          memory_files =
            try do
              ClaudeMd.get_memory_files()
              |> ClaudeMd.filter_injected_memory_files()
            rescue
              err ->
                Logger.error("[Context] Failed to load CLAUDE.md files: #{inspect(err)}")
                []
            end

          text = ClaudeMd.get_claude_mds(memory_files)
          if text == "", do: nil, else: text
      end

    current_date = "Today's date is #{Calendar.strftime(Date.utc_today(), "%Y-%m-%d")}."

    %{
      claude_md: claude_md_text,
      current_date: current_date
    }
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Git helpers
  # ─────────────────────────────────────────────────────────────────────────────

  defp fetch_git_status do
    with true <- git_available?(),
         {:ok, cwd} <- File.cwd(),
         true <- is_git_repo?(cwd),
         {:ok, branch} <- git_current_branch(),
         {:ok, default_branch} <- git_default_branch(),
         {:ok, status_raw} <- git_cmd(["--no-optional-locks", "status", "--short"]),
         {:ok, log} <-
           git_cmd(["--no-optional-locks", "log", "--oneline", "-n", "5"]),
         {:ok, user_name} <- git_config("user.name") do
      truncated_status =
        if String.length(status_raw) > @max_git_status_chars do
          String.slice(status_raw, 0, @max_git_status_chars) <>
            "\n... (truncated because it exceeds 2k characters. " <>
            "If you need more information, run \"git status\" using BashTool)"
        else
          status_raw
        end

      lines =
        [
          "This is the git status at the start of the conversation. " <>
            "Note that this status is a snapshot in time, and will not update during the conversation.",
          "Current branch: #{branch}",
          "Main branch (you will usually use this for PRs): #{default_branch}",
          if(user_name != "", do: "Git user: #{user_name}"),
          "Status:\n#{if truncated_status == "", do: "(clean)", else: truncated_status}",
          "Recent commits:\n#{log}"
        ]
        |> Enum.reject(&is_nil/1)

      Enum.join(lines, "\n\n")
    else
      _ -> nil
    end
  rescue
    err ->
      Logger.debug("[Context] git_status error: #{inspect(err)}")
      nil
  end

  defp git_available? do
    case System.find_executable("git") do
      nil -> false
      _ -> true
    end
  end

  defp is_git_repo?(dir) do
    case System.cmd("git", ["rev-parse", "--is-inside-work-tree"],
           cd: dir,
           stderr_to_stdout: true
         ) do
      {"true\n", 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp git_current_branch do
    case System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"],
           stderr_to_stdout: false
         ) do
      {output, 0} -> {:ok, String.trim(output)}
      _ -> {:error, :no_branch}
    end
  rescue
    _ -> {:error, :git_error}
  end

  defp git_default_branch do
    # Try common default branch names
    result =
      Enum.find_value(["main", "master", "develop"], fn branch ->
        case System.cmd("git", ["show-ref", "--verify", "--quiet", "refs/heads/#{branch}"],
               stderr_to_stdout: true
             ) do
          {_, 0} -> {:ok, branch}
          _ -> nil
        end
      end)

    result || {:ok, "main"}
  rescue
    _ -> {:ok, "main"}
  end

  defp git_cmd(args) do
    case System.cmd("git", args, stderr_to_stdout: false) do
      {output, 0} -> {:ok, String.trim(output)}
      _ -> {:error, :git_cmd_failed}
    end
  rescue
    _ -> {:error, :git_error}
  end

  defp git_config(key) do
    case System.cmd("git", ["config", key], stderr_to_stdout: false) do
      {output, 0} -> {:ok, String.trim(output)}
      _ -> {:ok, ""}
    end
  rescue
    _ -> {:ok, ""}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Misc helpers
  # ─────────────────────────────────────────────────────────────────────────────

  defp disabled_by_env? do
    System.get_env("CLAUDE_CODE_DISABLE_CLAUDE_MDS") in ["1", "true", "yes"]
  end
end
