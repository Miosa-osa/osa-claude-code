defmodule ClaudeCode.Constants.GithubApp do
  @moduledoc """
  GitHub App integration constants — PR title, body and workflow YAML template.

  Ported from: src/constants/github-app.ts
  """

  def pr_title, do: "Add Claude Code GitHub Workflow"

  def github_action_setup_docs_url,
    do: "https://github.com/anthropics/claude-code-action/blob/main/docs/setup.md"

  @doc """
  GitHub Actions workflow YAML content for the Claude Code integration.
  """
  def workflow_content do
    ~S"""
    name: Claude Code

    on:
      issue_comment:
        types: [created]
      pull_request_review_comment:
        types: [created]
      issues:
        types: [opened, assigned]
      pull_request_review:
        types: [submitted]

    jobs:
      claude:
        if: |
          (github.event_name == 'issue_comment' && contains(github.event.comment.body, '@claude')) ||
          (github.event_name == 'pull_request_review_comment' && contains(github.event.comment.body, '@claude')) ||
          (github.event_name == 'pull_request_review' && contains(github.event.review.body, '@claude')) ||
          (github.event_name == 'issues' && (contains(github.event.issue.body, '@claude') || contains(github.event.issue.title, '@claude')))
        runs-on: ubuntu-latest
        permissions:
          contents: read
          pull-requests: read
          issues: read
          id-token: write
          actions: read # Required for Claude to read CI results on PRs
        steps:
          - name: Checkout repository
            uses: actions/checkout@v4
            with:
              fetch-depth: 1

          - name: Run Claude Code
            id: claude
            uses: anthropics/claude-code-action@v1
            with:
              anthropic_api_key: ${{ secrets.ANTHROPIC_API_KEY }}

              # This is an optional setting that allows Claude to read CI results on PRs
              additional_permissions: |
                actions: read

              # Optional: Give a custom prompt to Claude. If this is not specified,
              # Claude will perform the instructions specified in the comment that tagged it.
              # prompt: 'Update the pull request description to include a summary of changes.'

              # Optional: Add claude_args to customize behavior and configuration
              # See https://github.com/anthropics/claude-code-action/blob/main/docs/usage.md
              # or https://code.claude.com/docs/en/cli-reference for available options
              # claude_args: '--allowed-tools Bash(gh pr:*)'

    """
  end

  @doc """
  Pull request body for the GitHub App setup PR.
  """
  def pr_body do
    """
    ## 🤖 Installing Claude Code GitHub App

    This PR adds a GitHub Actions workflow that enables Claude Code integration in our repository.
    """
  end
end
