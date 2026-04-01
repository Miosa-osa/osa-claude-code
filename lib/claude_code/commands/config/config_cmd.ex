defmodule ClaudeCode.Commands.Config do
  @moduledoc """
  `/config` (alias: `/settings`) — open the configuration panel.

  Ported from:
    src/commands/config/index.ts
    src/commands/config/config.tsx

  In the TS source this command renders a React `<Settings>` component
  pre-opened on the "Config" tab.  In the Elixir port there is no Ink/React
  renderer, so `call/1` returns a structured map that the CLI layer can use
  to decide how to present settings to the user:

    * `:view` — always `:config` (identifies the Settings tab)
    * `:config` — the current global config snapshot (for display / editing)

  Mutations are applied by calling `ClaudeCode.Utils.Config.set/2` or
  `ClaudeCode.Utils.Config.save_global_config/1` directly after the user
  makes selections in the host application's UI.
  """

  alias ClaudeCode.Utils.Config

  @name "config"
  @aliases ["settings"]
  @description "Open config panel"
  @type_tag :local_jsx

  # ── Metadata ──────────────────────────────────────────────────────────────

  @doc "Command name."
  @spec name() :: String.t()
  def name, do: @name

  @doc "Registered aliases for this command."
  @spec aliases() :: [String.t()]
  def aliases, do: @aliases

  @doc "Short description shown in `/help`."
  @spec description() :: String.t()
  def description, do: @description

  @doc "Command type — mirrors `type: 'local-jsx'` in TS."
  @spec type() :: atom()
  def type, do: @type_tag

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the config command.

  Returns a map with:
    * `:view`   — `:config` (which Settings tab to open)
    * `:config` — the current `GlobalConfig` snapshot

  The caller is responsible for presenting the data and applying any
  changes the user makes.
  """
  @spec call(keyword()) :: {:ok, map()} | {:error, String.t()}
  def call(_opts \\ []) do
    config = Config.get_global_config()
    {:ok, %{view: :config, config: config}}
  end
end
