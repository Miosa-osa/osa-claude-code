defmodule ClaudeCode.Commands.Teleport do
  @moduledoc """
  /teleport command — provision a remote cloud environment and teleport the
  current session to it.

  Ported from: src/commands/teleport/index.js

  ## Status

  The TypeScript source ships this command as a **disabled stub**
  (`isEnabled: () => false, isHidden: true`). No implementation has been
  released. This Elixir port preserves that behaviour: `enabled?/0` returns
  `false` and `call/0` returns an informational error.

  When the feature is activated upstream the stub will be replaced with the
  real implementation; update this module at that time.
  """

  # ── Public API ────────────────────────────────────────────────────────────

  @doc "Returns false — the teleport command is not yet available."
  @spec enabled?() :: false
  def enabled?, do: false

  @doc "Returns a not-available message."
  @spec call() :: {:error, String.t()}
  def call do
    {:error, "The /teleport command is not yet available."}
  end
end
