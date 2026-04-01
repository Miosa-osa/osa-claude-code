defmodule ClaudeCode.Plugins.Bundled.Init do
  @moduledoc """
  Built-in plugin initialization — called once at CLI startup.

  Ported from: src/plugins/bundled/index.ts

  The TypeScript module is intentionally minimal — it exists as the single
  place that calls `registerBuiltinPlugin()` for each built-in plugin that
  ships with the CLI.  At the time of porting, no built-in plugins had been
  migrated yet, so the function body is empty scaffolding.

  In Elixir, `init/0` is called by the application supervisor (or by
  `ClaudeCode.Setup.run/1`) before the REPL renders.  When new toggleable
  built-in plugins are added, `registerBuiltinPlugin/1` calls go here.

  ## Adding a new built-in plugin

  1. Define a plugin definition map (see `ClaudeCode.Plugins.BuiltinPlugins`
     for the expected shape).
  2. Call `ClaudeCode.Plugins.BuiltinPlugins.register/1` with the definition.

  ## Design note

  Not all bundled features should become built-in plugins. Use this for
  features that users should be able to explicitly enable or disable. For
  features with complex setup or automatic-enabling logic (e.g. browser
  integration), use `lib/claude_code/skills/bundled/` instead.
  """

  alias ClaudeCode.Plugins.BuiltinPlugins

  @doc """
  Registers all built-in plugins.

  Called once at startup before the first `getCommands()` / `get_commands/1`
  invocation so plugin skills appear in the command listing. Safe to call
  multiple times (registration is idempotent per plugin name).
  """
  @spec init() :: :ok
  def init do
    # No built-in plugins registered yet — this is scaffolding for migrating
    # bundled skills that should be user-toggleable.
    #
    # Example registration (uncomment and adapt when adding a plugin):
    #
    #   BuiltinPlugins.register(%{
    #     name: "my-plugin",
    #     description: "Does something useful",
    #     version: "1.0.0",
    #     default_enabled: true,
    #     is_available: fn -> true end,
    #     skills: [],
    #     hooks: nil,
    #     mcp_servers: nil
    #   })

    _ = BuiltinPlugins

    :ok
  end
end
