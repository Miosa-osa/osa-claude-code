defmodule ClaudeCode.ProjectOnboardingState do
  @moduledoc """
  Project-onboarding state — determines whether to show the onboarding UI and
  tracks completion.

  Ported from: src/projectOnboardingState.ts

  The onboarding flow presents two optional steps to new users:
  1. **workspace** — ask Claude to create an app or clone a repo (shown only
     when the working directory is empty).
  2. **claudemd** — run `/init` to create `CLAUDE.md` (shown only when the
     directory is not empty and no `CLAUDE.md` exists yet).

  Onboarding is suppressed after it has been seen four times, after the user
  completes all applicable steps, or when `IS_DEMO=1` is set.

  ## Usage

      # Check whether onboarding should be displayed at startup.
      if ClaudeCode.ProjectOnboardingState.should_show?() do
        # render onboarding UI
      end

      # After the user submits a prompt, mark onboarding complete if applicable.
      ClaudeCode.ProjectOnboardingState.maybe_mark_complete()

      # Increment the seen count when onboarding is displayed.
      ClaudeCode.ProjectOnboardingState.increment_seen_count()
  """

  alias ClaudeCode.Utils.Config

  # ── Step definition ────────────────────────────────────────────────────────

  @typedoc "A single onboarding step."
  @type step :: %{
          key: String.t(),
          text: String.t(),
          is_complete: boolean(),
          is_completable: boolean(),
          is_enabled: boolean()
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Returns the list of onboarding steps for the current working directory.

  Mirrors `getSteps()` in `src/projectOnboardingState.ts`.
  """
  @spec get_steps() :: [step()]
  def get_steps do
    cwd = get_cwd()
    has_claude_md = File.exists?(Path.join(cwd, "CLAUDE.md"))
    is_workspace_empty = dir_empty?(cwd)

    [
      %{
        key: "workspace",
        text: "Ask Claude to create a new app or clone a repository",
        is_complete: false,
        is_completable: true,
        is_enabled: is_workspace_empty
      },
      %{
        key: "claudemd",
        text: "Run /init to create a CLAUDE.md file with instructions for Claude",
        is_complete: has_claude_md,
        is_completable: true,
        is_enabled: not is_workspace_empty
      }
    ]
  end

  @doc """
  Returns `true` when all enabled, completable steps are complete.

  Mirrors `isProjectOnboardingComplete()` in `src/projectOnboardingState.ts`.
  """
  @spec complete?() :: boolean()
  def complete? do
    get_steps()
    |> Enum.filter(& &1.is_completable)
    |> Enum.filter(& &1.is_enabled)
    |> Enum.all?(& &1.is_complete)
  end

  @doc """
  Marks onboarding as complete in the project config if all steps are done.

  Short-circuits when `has_completed_project_onboarding` is already `true` in
  the cached config to avoid unnecessary filesystem reads.

  Mirrors `maybeMarkProjectOnboardingComplete()` in `src/projectOnboardingState.ts`.
  """
  @spec maybe_mark_complete() :: :ok
  def maybe_mark_complete do
    config = Config.get_current_project_config()

    unless Map.get(config, :has_completed_project_onboarding, false) do
      if complete?() do
        Config.save_current_project_config(fn current ->
          Map.put(current, :has_completed_project_onboarding, true)
        end)
      end
    end

    :ok
  end

  @doc """
  Returns `true` when the onboarding UI should be shown this session.

  Suppressed when:
  * `has_completed_project_onboarding` is `true` in the project config.
  * The user has already seen onboarding 4 or more times.
  * `IS_DEMO=1` is set in the environment.
  * All applicable steps are already complete.

  The result is memoised per process (mirrors the `memoize` wrapper in TS) to
  avoid repeated filesystem hits during the initial render.

  Mirrors `shouldShowProjectOnboarding()` in `src/projectOnboardingState.ts`.
  """
  @spec should_show?() :: boolean()
  def should_show? do
    # Per-process memoization (matches lodash memoize in the TS source).
    case Process.get(:project_onboarding_should_show) do
      nil ->
        result = compute_should_show()
        Process.put(:project_onboarding_should_show, result)
        result

      cached ->
        cached
    end
  end

  @doc """
  Increments the `project_onboarding_seen_count` counter in the project config.

  Mirrors `incrementProjectOnboardingSeenCount()` in `src/projectOnboardingState.ts`.
  """
  @spec increment_seen_count() :: :ok
  def increment_seen_count do
    Config.save_current_project_config(fn current ->
      count = Map.get(current, :project_onboarding_seen_count, 0)
      Map.put(current, :project_onboarding_seen_count, count + 1)
    end)
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  defp compute_should_show do
    config = Config.get_current_project_config()

    cond do
      Map.get(config, :has_completed_project_onboarding, false) -> false
      Map.get(config, :project_onboarding_seen_count, 0) >= 4 -> false
      System.get_env("IS_DEMO") == "1" -> false
      complete?() -> false
      true -> true
    end
  end

  defp get_cwd do
    if Code.ensure_loaded?(ClaudeCode.Bootstrap.State) do
      try do
        ClaudeCode.Bootstrap.State.get_cwd()
      rescue
        _ -> File.cwd!()
      end
    else
      File.cwd!()
    end
  end

  defp dir_empty?(path) do
    case File.ls(path) do
      {:ok, []} -> true
      _ -> false
    end
  end
end
