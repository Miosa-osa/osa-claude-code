defmodule ClaudeCode.Commands.SkillsCmd do
  @moduledoc """
  /skills command — list and browse available skills (plugins + built-ins).

  Ported from: src/commands/skills/skills.tsx

  The TS source renders a `<SkillsMenu>` component that shows all loaded
  skills with their descriptions and the MCP commands exposed by each
  skill. This Elixir port returns the same data in a structured format.

  ## Skills vs Commands

  A *skill* is a named capability loaded from a plugin's `skills/` directory
  or from the built-in skill registry. Each skill can expose one or more
  MCP-style commands that the model calls via the `Skill` tool.

  `commands` are the slash-commands registered by plugins (e.g. a plugin
  might add `/my-plugin-cmd` that maps to one of its skills).
  """

  alias ClaudeCode.Skills.Registry, as: SkillRegistry
  alias ClaudeCode.State.Store

  # ── Types ─────────────────────────────────────────────────────────────────

  @type skill_entry :: %{
          name: String.t(),
          description: String.t() | nil,
          source: :builtin | :plugin,
          plugin_name: String.t() | nil,
          commands: [command_entry()]
        }

  @type command_entry :: %{
          name: String.t(),
          description: String.t() | nil,
          type: String.t()
        }

  @type result :: %{
          skills: [skill_entry()],
          plugin_commands: [map()]
        }

  # ── Public API ────────────────────────────────────────────────────────────

  @doc """
  Return all available skills and plugin commands.
  """
  @spec call() :: {:ok, result()}
  def call do
    app_state = Store.get()

    # Loaded skills from the registry
    skills =
      SkillRegistry.list_skills()
      |> Enum.map(&to_skill_entry/1)

    # Plugin-registered slash commands (subset of all commands)
    plugin_commands =
      app_state.plugins.commands
      |> Enum.map(fn cmd ->
        %{
          name: cmd[:name] || "",
          description: cmd[:description] || "",
          plugin: cmd[:plugin_name] || ""
        }
      end)

    {:ok, %{skills: skills, plugin_commands: plugin_commands}}
  end

  @doc """
  Search skills by name or description substring.
  """
  @spec search(String.t()) :: {:ok, [skill_entry()]}
  def search(query) when is_binary(query) do
    {:ok, %{skills: all}} = call()
    q = String.downcase(query)

    matched =
      Enum.filter(all, fn skill ->
        String.contains?(String.downcase(skill.name), q) or
          (skill.description &&
             String.contains?(String.downcase(skill.description), q))
      end)

    {:ok, matched}
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp to_skill_entry(skill) do
    commands =
      (skill[:commands] || [])
      |> Enum.map(fn cmd ->
        %{
          name: cmd[:name] || cmd[:tool_name] || "",
          description: cmd[:description],
          type: cmd[:type] || "skill"
        }
      end)

    %{
      name: skill[:name] || "",
      description: skill[:description],
      source: skill[:source] || :builtin,
      plugin_name: skill[:plugin_name],
      commands: commands
    }
  end
end
