defmodule ClaudeCode.Commands.Version do
  @moduledoc """
  Version display command — prints the version this session is running (not
  the version that auto-update may have downloaded).

  Ported from: src/commands/version.ts

  The TS source is gated on `process.env.USER_TYPE === 'ant'`. We preserve
  that behaviour via an environment variable check; the command is hidden in
  production builds unless `USER_TYPE=ant` is set.
  """

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "version"

  def description,
    do: "Print the version this session is running (not what autoupdate downloaded)"

  @doc "Only enabled when USER_TYPE=ant."
  def enabled?, do: System.get_env("USER_TYPE") == "ant"
  def supports_non_interactive?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Return the current application version as a text result.

  When the build time is available it is appended in parentheses, mirroring
  the `MACRO.BUILD_TIME` branch in the TS source.
  """
  @spec run() :: {:ok, String.t()}
  def run do
    version = application_version()
    build_time = build_time()

    text =
      if build_time do
        "#{version} (built #{build_time})"
      else
        version
      end

    {:ok, text}
  end

  # ─────────────────────────────────────────────────────────────────────────────
  # Helpers
  # ─────────────────────────────────────────────────────────────────────────────

  defp application_version do
    case :application.get_key(:claude_code, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      _ -> "unknown"
    end
  end

  # Build time is injected at compile time via an environment variable.
  # Falls back to nil when not set (non-release builds).
  @build_time System.get_env("CLAUDE_CODE_BUILD_TIME")

  defp build_time, do: @build_time
end
