defmodule ClaudeCode.Commands do
  @moduledoc """
  Top-level command registry helpers.

  Ported from: src/commands.ts

  `src/commands.ts` is a large 550-line module that:

  1. Imports every built-in command module.
  2. Assembles the full command list (builtins + skills + plugin commands +
     workflow commands).
  3. Exports utility predicates and lookup helpers.

  In Elixir, the *registry GenServer* lives in `ClaudeCode.Commands.Registry`.
  This module provides the stateless helper functions and constants that mirror
  the TS exports consumed by the rest of the application.

  ## Availability requirement

  `meets_availability_requirement?/1` mirrors `meetsAvailabilityRequirement`
  from the TS source.  Commands can declare an `availability` list of
  `:claude_ai` and/or `:console`.  A command without an `availability` key is
  always available.

  ## Remote / bridge safety sets

  `remote_safe_command?/1` and `bridge_safe_command?/1` mirror the TS
  `REMOTE_SAFE_COMMANDS` and `BRIDGE_SAFE_COMMANDS` sets plus the
  `isBridgeSafeCommand` predicate.

  ## Description formatting

  `format_description_with_source/1` appends a source annotation to a
  command's description for user-facing UIs (typeahead, help screens).

  ## Delegation

  `get_commands/1`, `find_command/2`, `has_command?/2`, and `get_command!/2`
  delegate to `ClaudeCode.Commands.Registry` so callers don't need to
  distinguish between the two modules.
  """

  alias ClaudeCode.Commands.Registry

  # ── Availability ───────────────────────────────────────────────────────────

  @doc """
  Returns `true` when the command is available for the current user.

  A command is universally available when it has no `:availability` key.
  Otherwise at least one availability requirement must be satisfied:

  * `:claude_ai`  — user is a Claude.ai subscriber (OAuth auth)
  * `:console`    — user is a direct 1P API customer (not 3P, not claude.ai)
  """
  @spec meets_availability_requirement?(map()) :: boolean()
  def meets_availability_requirement?(%{availability: requirements})
      when is_list(requirements) and requirements != [] do
    Enum.any?(requirements, &availability_satisfied?/1)
  end

  def meets_availability_requirement?(_cmd), do: true

  # ── Remote / bridge safety ─────────────────────────────────────────────────

  @doc """
  Returns `true` when the command is safe to show in `--remote` mode.

  Remote-safe commands only affect local TUI state and have no dependency on
  the local filesystem, git, shell, IDE, MCP, or local execution context.

  Mirrors the `REMOTE_SAFE_COMMANDS` set in `src/commands.ts`.
  """
  @spec remote_safe_command?(map()) :: boolean()
  def remote_safe_command?(%{name: name}), do: name in remote_safe_command_names()

  @doc """
  Returns `true` when the command may be executed when received over the
  Remote Control bridge (mobile/web client).

  * `local-jsx` commands are always blocked (they render terminal UI).
  * `prompt` commands are always allowed (they expand to text for the model).
  * `local` commands must be in the explicit bridge-safe allowlist.

  Mirrors `isBridgeSafeCommand` in `src/commands.ts`.
  """
  @spec bridge_safe_command?(map()) :: boolean()
  def bridge_safe_command?(%{type: "local-jsx"}), do: false
  def bridge_safe_command?(%{type: :local_jsx}), do: false
  def bridge_safe_command?(%{type: "prompt"}), do: true
  def bridge_safe_command?(%{type: :prompt}), do: true
  def bridge_safe_command?(%{name: name}), do: name in bridge_safe_command_names()

  @doc """
  Filters `commands` to only those safe for `--remote` mode.

  Mirrors `filterCommandsForRemoteMode` in `src/commands.ts`.
  """
  @spec filter_commands_for_remote_mode([map()]) :: [map()]
  def filter_commands_for_remote_mode(commands) do
    Enum.filter(commands, &remote_safe_command?/1)
  end

  # ── Description formatting ──────────────────────────────────────────────────

  @doc """
  Formats a command's description with a source annotation for user-facing UIs.

  For model-facing prompts (e.g. SkillTool), use `cmd.description` directly.

  Mirrors `formatDescriptionWithSource` in `src/commands.ts`.
  """
  @spec format_description_with_source(map()) :: String.t()
  def format_description_with_source(%{type: type} = cmd) when type in ["prompt", :prompt] do
    desc = Map.get(cmd, :description, "")
    kind = Map.get(cmd, :kind)
    source = Map.get(cmd, :source)
    plugin_name = get_in(cmd, [:plugin_info, :manifest, :name])

    cond do
      kind in ["workflow", :workflow] ->
        "#{desc} (workflow)"

      source in ["plugin", :plugin] ->
        if plugin_name, do: "(#{plugin_name}) #{desc}", else: "#{desc} (plugin)"

      source in ["builtin", :builtin, "mcp", :mcp] ->
        desc

      source in ["bundled", :bundled] ->
        "#{desc} (bundled)"

      true ->
        source_label = setting_source_name(source)
        "#{desc} (#{source_label})"
    end
  end

  def format_description_with_source(%{description: desc}), do: desc
  def format_description_with_source(_), do: ""

  # ── Lookup helpers (delegate to Registry) ─────────────────────────────────

  @doc """
  Returns all available commands for `cwd`.

  Delegates to `ClaudeCode.Commands.Registry.list/0` after applying
  availability and enabled checks.
  """
  @spec get_commands(String.t()) :: [map()]
  def get_commands(_cwd) do
    Registry.list()
    |> Enum.filter(&meets_availability_requirement?/1)
    |> Enum.filter(&command_enabled?/1)
  end

  @doc """
  Finds a command by name or alias. Returns `nil` when not found.

  Mirrors `findCommand` in `src/commands.ts`.
  """
  @spec find_command(String.t(), [map()]) :: map() | nil
  def find_command(name, commands) do
    lower = String.downcase(name)

    Enum.find(commands, fn cmd ->
      canonical = Map.get(cmd, :name, "")
      aliases = Map.get(cmd, :aliases, [])

      String.downcase(canonical) == lower or
        Enum.any?(aliases, &(String.downcase(&1) == lower))
    end)
  end

  @doc """
  Returns `true` when `commands` contains a command matching `name` or any alias.

  Mirrors `hasCommand` in `src/commands.ts`.
  """
  @spec has_command?(String.t(), [map()]) :: boolean()
  def has_command?(name, commands), do: not is_nil(find_command(name, commands))

  @doc """
  Returns the command matching `name` from `commands`.

  Raises `KeyError` when not found (mirrors the TS `getCommand` which throws
  `ReferenceError`).

  Mirrors `getCommand` in `src/commands.ts`.
  """
  @spec get_command!(String.t(), [map()]) :: map()
  def get_command!(name, commands) do
    case find_command(name, commands) do
      nil ->
        available =
          Enum.map_join(commands, ", ", fn cmd ->
            n = Map.get(cmd, :name, "")
            aliases = Map.get(cmd, :aliases, [])
            if aliases == [], do: n, else: "#{n} (aliases: #{Enum.join(aliases, ", ")})"
          end)

        raise KeyError,
          message:
            "Command #{name} not found. Available commands: #{available}"

      cmd ->
        cmd
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  # Returns the display label for a settings source atom/string.
  # Mirrors getSettingSourceName from src/utils/settings/constants.ts.
  defp setting_source_name(source) do
    case to_string(source || "") do
      "global" -> "user"
      "local" -> "project"
      other -> other
    end
  end

  defp availability_satisfied?(:claude_ai), do: claude_ai_subscriber?()
  defp availability_satisfied?("claude_ai"), do: claude_ai_subscriber?()
  defp availability_satisfied?(:console), do: console_api_user?()
  defp availability_satisfied?("console"), do: console_api_user?()
  defp availability_satisfied?(_), do: false

  defp claude_ai_subscriber? do
    # Delegates to ClaudeCode.Utils.Auth when available.
    if Code.ensure_loaded?(ClaudeCode.Utils.Auth) do
      apply(ClaudeCode.Utils.Auth, :claude_ai_subscriber?, [])
    else
      false
    end
  end

  defp console_api_user? do
    if Code.ensure_loaded?(ClaudeCode.Utils.Auth) do
      not claude_ai_subscriber?() and
        not apply(ClaudeCode.Utils.Auth, :using_3p_services?, []) and
        apply(ClaudeCode.Utils.Auth, :first_party_anthropic_base_url?, [])
    else
      false
    end
  end

  defp command_enabled?(%{is_enabled: f}) when is_function(f, 0) do
    try do
      f.()
    rescue
      _ -> false
    end
  end

  defp command_enabled?(_), do: true

  # ── Remote / bridge name sets ──────────────────────────────────────────────

  # Mirrors REMOTE_SAFE_COMMANDS (by command name).
  defp remote_safe_command_names do
    ~w(session exit clear help theme color vim cost usage copy btw feedback plan keybindings statusline stickers mobile)
  end

  # Mirrors BRIDGE_SAFE_COMMANDS (by command name).
  defp bridge_safe_command_names do
    ~w(compact clear cost summary release-notes files)
  end
end
