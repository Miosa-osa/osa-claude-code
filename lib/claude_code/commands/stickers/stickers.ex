defmodule ClaudeCode.Commands.Stickers do
  @moduledoc """
  Stickers command — opens the Claude Code sticker ordering page in the
  user's default browser.

  Ported from: src/commands/stickers/stickers.ts
  """

  @stickers_url "https://www.stickermule.com/claudecode"

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "stickers"
  def description, do: "Order Claude Code stickers"
  def supports_non_interactive?, do: false

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  Open the stickers page in the browser.

  Returns `{:ok, message}` or `{:error, reason}`.
  """
  @spec run() :: {:ok, String.t()} | {:error, String.t()}
  def run do
    opener =
      cond do
        System.find_executable("xdg-open") -> "xdg-open"
        System.find_executable("open") -> "open"
        System.find_executable("start") -> "start"
        true -> nil
      end

    case opener do
      nil ->
        {:ok, "Failed to open browser. Visit: #{@stickers_url}"}

      cmd ->
        case System.cmd(cmd, [@stickers_url], stderr_to_stdout: true) do
          {_, 0} ->
            {:ok, "Opening sticker page in browser\u2026"}

          _ ->
            {:ok, "Failed to open browser. Visit: #{@stickers_url}"}
        end
    end
  rescue
    _ -> {:ok, "Failed to open browser. Visit: #{@stickers_url}"}
  end

  @doc "Stickers URL."
  def stickers_url, do: @stickers_url
end
