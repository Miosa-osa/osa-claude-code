defmodule ClaudeCode.Plugins.BuiltinPlugins do
  @moduledoc """
  Built-in plugin registry.

  Ported from: src/plugins/builtinPlugins.ts

  Manages built-in plugins that ship with the CLI and can be enabled/disabled
  by users via the `/plugin` UI. Built-in plugins differ from bundled skills in
  that they appear in the plugin UI, support user enable/disable toggling
  (persisted to user settings), and can bundle skills, hooks, and MCP servers.

  Plugin IDs use the format `{name}@builtin` to distinguish them from
  marketplace plugins (`{name}@{marketplace}`).

  ## Usage

      # At startup, register each built-in plugin
      BuiltinPlugins.register(%{
        name: "my-plugin",
        description: "Does something useful",
        version: "1.0.0",
        default_enabled: true,
        is_available: fn -> true end,
        skills: [...],
        hooks: [...],
        mcp_servers: [...]
      })

      # Query enabled/disabled plugins
      %{enabled: enabled, disabled: disabled} = BuiltinPlugins.get_plugins(settings)
  """

  use Agent

  @builtin_marketplace_name "builtin"

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Definition of a built-in plugin."
  @type plugin_definition :: %{
          name: String.t(),
          description: String.t(),
          version: String.t(),
          default_enabled: boolean(),
          is_available: (-> boolean()) | nil,
          skills: [map()],
          hooks: [map()] | nil,
          mcp_servers: [map()] | nil
        }

  @typedoc "A loaded plugin instance."
  @type loaded_plugin :: %{
          name: String.t(),
          manifest: %{name: String.t(), description: String.t(), version: String.t()},
          path: String.t(),
          source: String.t(),
          repository: String.t(),
          enabled: boolean(),
          is_builtin: true,
          hooks_config: [map()] | nil,
          mcp_servers: [map()] | nil
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc "Start the plugin registry agent."
  @spec start_link(any()) :: Agent.on_start()
  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{} end, name: __MODULE__)
  end

  @doc "The marketplace identifier for built-in plugins."
  @spec builtin_marketplace_name() :: String.t()
  def builtin_marketplace_name, do: @builtin_marketplace_name

  @doc """
  Register a built-in plugin definition.

  Mirrors `registerBuiltinPlugin` in `src/plugins/builtinPlugins.ts`.
  """
  @spec register(plugin_definition()) :: :ok
  def register(definition) do
    Agent.update(__MODULE__, fn plugins ->
      Map.put(plugins, definition.name, definition)
    end)
  end

  @doc """
  Check whether a plugin ID represents a built-in plugin.

  Built-in IDs end with `@builtin`.

  Mirrors `isBuiltinPluginId` in `src/plugins/builtinPlugins.ts`.
  """
  @spec builtin_plugin_id?(String.t()) :: boolean()
  def builtin_plugin_id?(plugin_id) do
    String.ends_with?(plugin_id, "@#{@builtin_marketplace_name}")
  end

  @doc """
  Get a specific built-in plugin definition by name.

  Mirrors `getBuiltinPluginDefinition` in `src/plugins/builtinPlugins.ts`.
  """
  @spec get_definition(String.t()) :: plugin_definition() | nil
  def get_definition(name) do
    Agent.get(__MODULE__, fn plugins -> Map.get(plugins, name) end)
  end

  @doc """
  Get all registered built-in plugins, split into enabled/disabled.

  `settings` should be a map containing an `"enabledPlugins"` key whose value
  is a map from plugin ID strings to booleans (user overrides).

  Plugins whose `is_available.()` returns `false` are omitted entirely.

  Mirrors `getBuiltinPlugins` in `src/plugins/builtinPlugins.ts`.
  """
  @spec get_plugins(map()) :: %{enabled: [loaded_plugin()], disabled: [loaded_plugin()]}
  def get_plugins(settings \\ %{}) do
    enabled_plugins_settings = Map.get(settings, "enabledPlugins", %{})

    Agent.get(__MODULE__, fn plugins_map ->
      {enabled, disabled} =
        Enum.reduce(plugins_map, {[], []}, fn {name, definition}, {en, dis} ->
          available =
            if is_function(definition[:is_available]) do
              definition.is_available.()
            else
              true
            end

          if not available do
            {en, dis}
          else
            plugin_id = "#{name}@#{@builtin_marketplace_name}"
            user_setting = Map.get(enabled_plugins_settings, plugin_id)

            is_enabled =
              if not is_nil(user_setting) do
                user_setting == true
              else
                Map.get(definition, :default_enabled, true)
              end

            plugin = %{
              name: name,
              manifest: %{
                name: name,
                description: Map.get(definition, :description, ""),
                version: Map.get(definition, :version, "0.0.0")
              },
              path: @builtin_marketplace_name,
              source: plugin_id,
              repository: plugin_id,
              enabled: is_enabled,
              is_builtin: true,
              hooks_config: Map.get(definition, :hooks),
              mcp_servers: Map.get(definition, :mcp_servers)
            }

            if is_enabled, do: {en ++ [plugin], dis}, else: {en, dis ++ [plugin]}
          end
        end)

      %{enabled: enabled, disabled: disabled}
    end)
  end

  @doc """
  Get skill commands from all enabled built-in plugins.

  Mirrors `getBuiltinPluginSkillCommands` in `src/plugins/builtinPlugins.ts`.
  """
  @spec get_plugin_skill_commands(map()) :: [map()]
  def get_plugin_skill_commands(settings \\ %{}) do
    %{enabled: enabled_plugins} = get_plugins(settings)

    Enum.flat_map(enabled_plugins, fn plugin ->
      definition = get_definition(plugin.name)

      case Map.get(definition || %{}, :skills, []) do
        nil -> []
        skills -> Enum.map(skills, &skill_definition_to_command/1)
      end
    end)
  end

  @doc """
  Clear the plugin registry.

  Mirrors `clearBuiltinPlugins` in `src/plugins/builtinPlugins.ts`.
  """
  @spec clear() :: :ok
  def clear do
    Agent.update(__MODULE__, fn _ -> %{} end)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp skill_definition_to_command(definition) do
    %{
      type: :prompt,
      name: Map.get(definition, :name, ""),
      description: Map.get(definition, :description, ""),
      has_user_specified_description: true,
      allowed_tools: Map.get(definition, :allowed_tools, []),
      argument_hint: Map.get(definition, :argument_hint),
      when_to_use: Map.get(definition, :when_to_use),
      model: Map.get(definition, :model),
      disable_model_invocation: Map.get(definition, :disable_model_invocation, false),
      user_invocable: Map.get(definition, :user_invocable, true),
      content_length: 0,
      # Use "bundled" not "builtin" — matches TypeScript source comment:
      # 'bundled' keeps these in skill listings, analytics, and prompt-truncation
      # exemption. The user-toggleable aspect is tracked on the loaded plugin.
      source: "bundled",
      loaded_from: "bundled",
      hooks: Map.get(definition, :hooks),
      context: Map.get(definition, :context),
      agent: Map.get(definition, :agent),
      is_enabled: Map.get(definition, :is_enabled, fn -> true end),
      is_hidden: not Map.get(definition, :user_invocable, true),
      progress_message: "running",
      get_prompt_for_command: Map.get(definition, :get_prompt_for_command)
    }
  end
end
