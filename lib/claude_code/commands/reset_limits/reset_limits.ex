defmodule ClaudeCode.Commands.ResetLimits do
  @moduledoc """
  `/reset-limits` — stub command (not available in external builds).

  Ported from: src/commands/reset-limits/index.js

  The TS source exports a stub with `isEnabled: () => false` and
  `isHidden: true`.  This is a no-op placeholder — the real implementation
  only exists in internal Anthropic builds.

  In this Elixir port the command is always disabled and hidden.  Calling
  `call/1` returns an informational message explaining that it is not
  available.
  """

  @name "reset-limits"
  @type_tag :local

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec type() :: atom()
  def type, do: @type_tag

  @doc "Always `false` — this command is not available externally."
  @spec is_enabled?() :: boolean()
  def is_enabled?, do: false

  @doc "Always hidden from `/help`."
  @spec is_visible?() :: boolean()
  def is_visible?, do: false

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the reset-limits command.

  Always returns an error because this command is not enabled.
  """
  @spec call(keyword()) :: {:error, String.t()}
  def call(_opts \\ []) do
    {:error, "The reset-limits command is not available in this build."}
  end
end
