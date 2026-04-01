defmodule ClaudeCode.Commands.Feedback do
  @moduledoc """
  Feedback submission command — opens the Claude Code feedback form in the
  browser.

  Ported from: src/commands/feedback/

  The command is disabled for Bedrock/Vertex/Foundry users, when
  `DISABLE_FEEDBACK_COMMAND` is set, when essential-traffic-only mode is
  active, for Anthropic employees (`USER_TYPE=ant`), or when the
  `allow_product_feedback` policy gate is not satisfied.

  Aliases: `bug`
  """

  require Logger

  @feedback_url "https://claude.ai/code/feedback"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "feedback"
  def aliases, do: ["bug"]
  def description, do: "Submit feedback about Claude Code"
  def argument_hint, do: "[report]"

  @doc "Check whether the feedback command is enabled for this user/environment."
  def enabled? do
    not disabled_by_env?() and
      not cloud_provider?() and
      not essential_traffic_only?() and
      System.get_env("USER_TYPE") != "ant"
  end

  defp disabled_by_env? do
    System.get_env("DISABLE_FEEDBACK_COMMAND") in ["1", "true", "yes", "on"] or
      System.get_env("DISABLE_BUG_COMMAND") in ["1", "true", "yes", "on"]
  end

  defp cloud_provider? do
    Enum.any?(
      ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"],
      &(System.get_env(&1) in ["1", "true", "yes", "on"])
    )
  end

  # Essential-traffic-only mode means the user has opted out of non-essential
  # network requests. In that mode no feedback telemetry should be sent.
  defp essential_traffic_only? do
    System.get_env("CLAUDE_CODE_ESSENTIAL_TRAFFIC_ONLY") in ["1", "true", "yes", "on"]
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Open the feedback form in the browser.

  `args` is an optional pre-filled report string. When non-empty it is
  appended to the feedback URL as a query parameter.

  Returns `{:ok, message}` or `{:error, reason}`.
  """
  @spec run(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def run(args \\ "") do
    url = build_url(String.trim(args))
    open_browser(url)
  end

  defp build_url(""), do: @feedback_url

  defp build_url(report) do
    "#{@feedback_url}?#{URI.encode_query(%{"report" => report})}"
  end

  defp open_browser(url) do
    opener =
      cond do
        System.find_executable("xdg-open") -> "xdg-open"
        System.find_executable("open") -> "open"
        true -> nil
      end

    case opener do
      nil ->
        {:ok, "Submit feedback at: #{url}"}

      cmd ->
        case System.cmd(cmd, [url], stderr_to_stdout: true) do
          {_, 0} ->
            {:ok, "Opening feedback form in your browser…"}

          _ ->
            {:ok, "Could not open browser. Submit feedback at: #{url}"}
        end
    end
  rescue
    _ -> {:ok, "Submit feedback at: #{url}"}
  end

  @doc "Feedback form URL."
  def feedback_url, do: @feedback_url
end
