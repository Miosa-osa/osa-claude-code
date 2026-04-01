defmodule ClaudeCode.Commands.OutputStyle do
  @moduledoc """
  `/output-style` — deprecated command; redirects to `/config`.

  Ported from:
    src/commands/output-style/index.ts
    src/commands/output-style/output-style.tsx

  The TS source marks this command as `isHidden: true` with the description
  "Deprecated: use /config to change output style".

  In this Elixir port `call/1` returns a deprecation message directing the
  user to `/config`.  The command remains registered for backwards
  compatibility but is excluded from the help output via `is_visible?/0`.
  """

  @name "output-style"
  @description "Deprecated: use /config to change output style"
  @type_tag :local_jsx
  @deprecated_message "This command is deprecated. Use /config to change the output style."

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  @doc "Always returns `false` — this command is hidden in the help output."
  @spec is_visible?() :: boolean()
  def is_visible?, do: false

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the output-style command.

  Always returns the deprecation notice regardless of arguments.
  """
  @spec call(String.t(), keyword()) :: {:ok, String.t()}
  def call(_args \\ "", _opts \\ []) do
    {:ok, @deprecated_message}
  end
end
