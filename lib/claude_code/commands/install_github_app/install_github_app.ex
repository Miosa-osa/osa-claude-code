defmodule ClaudeCode.Commands.InstallGitHubApp do
  @moduledoc """
  /install-github-app command — set up GitHub Actions for Claude Code.

  Ported from: src/commands/install-github-app/install-github-app.tsx and
               src/commands/install-github-app/setupGitHubActions.ts

  ## Flow

  The wizard walks through these steps in sequence:

    1. **check-gh**         — verify `gh` CLI is installed and authenticated.
    2. **choose-repo**      — let the user pick a repository (default: current git
                             remote; can enter a custom `owner/repo` string).
    3. **check-secret**     — check whether `ANTHROPIC_API_KEY` already exists as
                             a GitHub Actions secret.
    4. **api-key**          — collect or confirm the API key / OAuth token to use.
    5. **existing-workflow** — warn if a `.github/workflows/claude.yml` already
                             exists (ask to overwrite).
    6. **warnings**         — surface any pre-flight issues (missing gh, bad auth).
    7. **creating**         — run `setupGitHubActions` (write workflow files, set
                             the secret via `gh secret set`).
    8. **oauth-flow**       — (optional) OAuth path when user has no API key.
    9. **success**          — show confirmation and link to docs.
    10. **error**           — surface any error with guidance.

  In the Elixir port each step is a function clause returning a tagged result
  that a caller (CLI wizard, test) can drive sequentially.

  ## External commands

  Uses `System.cmd/3` to call `gh` — no port / NIF required.
  """

  require Logger

  alias ClaudeCode.Services.Analytics
  alias ClaudeCode.Utils.Auth

  @github_action_docs_url "https://docs.anthropic.com/en/docs/claude-code/github-actions"

  @default_workflows ["claude", "claude-review"]
  @default_secret_name "ANTHROPIC_API_KEY"

  # ── Types ─────────────────────────────────────────────────────────────────

  @type workflow :: String.t()

  @type warning :: %{
          title: String.t(),
          message: String.t(),
          instructions: [String.t()]
        }

  @type state :: %{
          step: step(),
          selected_repo_name: String.t(),
          current_repo: String.t(),
          use_current_repo: boolean(),
          api_key_or_oauth_token: String.t(),
          use_existing_key: boolean(),
          current_workflow_install_step: non_neg_integer(),
          warnings: [warning()],
          secret_exists: boolean(),
          secret_name: String.t(),
          use_existing_secret: boolean(),
          workflow_exists: boolean(),
          selected_workflows: [workflow()],
          selected_api_key_option: :existing | :new | :oauth,
          auth_type: :api_key | :oauth
        }

  @type step ::
          :check_gh
          | :choose_repo
          | :check_secret
          | :api_key
          | :existing_workflow
          | :warnings
          | :creating
          | :oauth_flow
          | :success
          | :error

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Build initial state for a new installation wizard session.
  """
  @spec initial_state() :: state()
  def initial_state do
    existing_key = Auth.get_anthropic_api_key()
    auth_enabled = Auth.anthropic_auth_enabled?()

    %{
      step: :check_gh,
      selected_repo_name: "",
      current_repo: "",
      use_current_repo: false,
      api_key_or_oauth_token: "",
      use_existing_key: existing_key != nil,
      current_workflow_install_step: 0,
      warnings: [],
      secret_exists: false,
      secret_name: @default_secret_name,
      use_existing_secret: true,
      workflow_exists: false,
      selected_workflows: @default_workflows,
      selected_api_key_option:
        cond do
          existing_key -> :existing
          auth_enabled -> :oauth
          true -> :new
        end,
      auth_type: :api_key
    }
  end

  @doc """
  Check whether the GitHub CLI is installed and authenticated.

  Returns `{:ok, warnings}` where `warnings` is a list of `warning()` maps
  describing any problems found (empty list = all checks passed).
  """
  @spec check_github_cli() :: {:ok, [warning()]}
  def check_github_cli do
    Analytics.log_event("tengu_install_github_app_started", %{})

    warnings = []

    # Check gh is installed
    warnings =
      case System.cmd("gh", ["--version"], stderr_to_stdout: true) do
        {_, 0} ->
          warnings

        _ ->
          warnings ++
            [
              %{
                title: "GitHub CLI not found",
                message: "GitHub CLI (gh) does not appear to be installed or accessible.",
                instructions: [
                  "Install GitHub CLI from https://cli.github.com/",
                  "macOS: brew install gh",
                  "Windows: winget install --id GitHub.cli",
                  "Linux: See installation instructions at https://github.com/cli/cli#installation"
                ]
              }
            ]
      end

    # Check auth status
    warnings =
      case System.cmd("gh", ["auth", "status", "-a"], stderr_to_stdout: true) do
        {_, 0} ->
          warnings

        _ ->
          warnings ++
            [
              %{
                title: "GitHub CLI not authenticated",
                message: "GitHub CLI does not appear to be authenticated.",
                instructions: [
                  "Run: gh auth login",
                  "Follow the prompts to authenticate with GitHub",
                  "Or set up authentication using environment variables or other methods"
                ]
              }
            ]
      end

    {:ok, warnings}
  end

  @doc """
  Detect the current git remote as a `owner/repo` string (best-effort).
  Returns `nil` when not in a git repo or no remote is configured.
  """
  @spec detect_current_repo() :: String.t() | nil
  def detect_current_repo do
    case System.cmd("git", ["remote", "get-url", "origin"], stderr_to_stdout: true) do
      {output, 0} ->
        parse_github_remote(String.trim(output))

      _ ->
        nil
    end
  end

  @doc """
  Check whether a GitHub Actions secret already exists in the given repo.

  Returns `{:ok, boolean()}` — true when the secret exists.
  """
  @spec check_secret_exists(repo :: String.t(), secret_name :: String.t()) ::
          {:ok, boolean()} | {:error, String.t()}
  def check_secret_exists(repo, secret_name \\ @default_secret_name) do
    case System.cmd("gh", ["secret", "list", "--repo", repo, "--json", "name"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case Jason.decode(output) do
          {:ok, secrets} ->
            exists? = Enum.any?(secrets, &(&1["name"] == secret_name))
            {:ok, exists?}

          _ ->
            {:ok, false}
        end

      {err, _} ->
        {:error, err}
    end
  end

  @doc """
  Check whether a workflow file already exists in the given repo directory.
  `workflow_name` is just the base name (e.g. `"claude"`).
  """
  @spec workflow_exists?(cwd :: String.t(), workflow_name :: String.t()) :: boolean()
  def workflow_exists?(cwd \\ File.cwd!(), workflow_name) do
    path = Path.join([cwd, ".github", "workflows", "#{workflow_name}.yml"])
    File.exists?(path)
  end

  @doc """
  Run the full GitHub Actions setup: write workflow files and set the secret.

  Returns `{:ok, message}` on success or `{:error, message}` on failure.

  Options:
    - `:repo`           — `owner/repo` string (required)
    - `:secret_name`    — secret name (default: `"ANTHROPIC_API_KEY"`)
    - `:api_key`        — API key value to set as secret
    - `:use_existing_secret` — if true, skip setting the secret
    - `:selected_workflows`  — list of workflow names to write (default: all)
    - `:cwd`            — working directory (default: `File.cwd!()`)
  """
  @spec setup_github_actions(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def setup_github_actions(opts) do
    repo = Keyword.fetch!(opts, :repo)
    secret_name = Keyword.get(opts, :secret_name, @default_secret_name)
    api_key = Keyword.get(opts, :api_key)
    use_existing = Keyword.get(opts, :use_existing_secret, false)
    workflows = Keyword.get(opts, :selected_workflows, @default_workflows)
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    with :ok <- write_workflow_files(cwd, workflows),
         :ok <- maybe_set_secret(repo, secret_name, api_key, use_existing) do
      count = length(workflows)
      noun = if count == 1, do: "workflow", else: "workflows"

      Analytics.log_event("tengu_install_github_app_success", %{
        workflow_count: count,
        used_existing_secret: use_existing
      })

      {:ok,
       "Successfully set up #{count} #{noun} in #{repo}. " <>
         "See #{@github_action_docs_url} for usage details."}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp write_workflow_files(cwd, workflows) do
    workflows_dir = Path.join([cwd, ".github", "workflows"])

    case File.mkdir_p(workflows_dir) do
      :ok ->
        results =
          Enum.map(workflows, fn workflow ->
            path = Path.join(workflows_dir, "#{workflow}.yml")
            content = workflow_template(workflow)
            File.write(path, content)
          end)

        case Enum.find(results, &match?({:error, _}, &1)) do
          nil -> :ok
          {:error, reason} -> {:error, "Failed to write workflow file: #{inspect(reason)}"}
        end

      {:error, reason} ->
        {:error, "Failed to create .github/workflows directory: #{inspect(reason)}"}
    end
  end

  defp maybe_set_secret(_repo, _secret_name, _api_key, true), do: :ok
  defp maybe_set_secret(_repo, _secret_name, nil, false), do: :ok

  defp maybe_set_secret(repo, secret_name, api_key, false) do
    case System.cmd(
           "gh",
           ["secret", "set", secret_name, "--repo", repo, "--body", api_key],
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {err, _} -> {:error, "Failed to set secret: #{String.trim(err)}"}
    end
  end

  defp parse_github_remote(url) do
    cond do
      # SSH: git@github.com:owner/repo.git
      String.match?(url, ~r|git@github\.com:([^/]+/[^.]+)|) ->
        [_, match] = Regex.run(~r|git@github\.com:(.+?)(?:\.git)?$|, url)
        match

      # HTTPS: https://github.com/owner/repo.git
      String.match?(url, ~r|https://github\.com/([^/]+/[^/]+)|) ->
        [_, match] = Regex.run(~r|https://github\.com/(.+?)(?:\.git)?$|, url)
        match

      true ->
        nil
    end
  rescue
    _ -> nil
  end

  # Minimal workflow template for each workflow name.
  defp workflow_template("claude") do
    """
    name: Claude Code
    on:
      issue_comment:
        types: [created]
      pull_request_review_comment:
        types: [created]
    jobs:
      claude:
        if: contains(github.event.comment.body, '@claude')
        runs-on: ubuntu-latest
        steps:
          - uses: actions/checkout@v4
          - uses: anthropics/claude-code-action@beta
            with:
              anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}
    """
  end

  defp workflow_template("claude-review") do
    """
    name: Claude Code Review
    on:
      pull_request:
        types: [opened, synchronize]
    jobs:
      review:
        runs-on: ubuntu-latest
        steps:
          - uses: actions/checkout@v4
          - uses: anthropics/claude-code-action@beta
            with:
              anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}
              direct_prompt: |
                Please review the changes in this pull request.
    """
  end

  defp workflow_template(name) do
    """
    name: Claude Code (#{name})
    on: [push]
    jobs:
      claude:
        runs-on: ubuntu-latest
        steps:
          - uses: actions/checkout@v4
          - uses: anthropics/claude-code-action@beta
            with:
              anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}
    """
  end
end
