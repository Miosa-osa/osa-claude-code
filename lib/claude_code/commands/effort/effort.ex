defmodule ClaudeCode.Commands.Effort do
  @moduledoc """
  `/effort [low|medium|high|max|auto]` — set the thinking effort level.

  Ported from:
    src/commands/effort/index.ts
    src/commands/effort/effort.tsx

  ## Effort levels

  | Level  | Description                                              |
  |--------|----------------------------------------------------------|
  | `low`  | Quick, straightforward implementation                    |
  | `medium` | Balanced approach with standard testing                |
  | `high` | Comprehensive implementation with extensive testing      |
  | `max`  | Maximum capability with deepest reasoning (Opus 4.6 only)|
  | `auto` | Use the default effort for the selected model            |

  ## Behaviour

  * No args / `"current"` / `"status"` → display current effort level.
  * `"auto"` / `"unset"` → clear the persisted effort so the model default
    applies.
  * Valid level → persist to `userSettings` and update app state.
  * If `CLAUDE_CODE_EFFORT_LEVEL` is set and conflicts with the requested
    value, a warning is returned (the env var wins at runtime).

  ## Env var override

  `CLAUDE_CODE_EFFORT_LEVEL` overrides the persisted level for the current
  process.  The command respects this by warning the user when it conflicts.

  ## Related modules

  * `ClaudeCode.Utils.Effort` — effort resolution and description helpers
  * `ClaudeCode.State.Store` — app state with `:effort_value`
  * `ClaudeCode.Utils.Config` — settings persistence
  """

  alias ClaudeCode.State.Store
  alias ClaudeCode.Utils.Config
  alias ClaudeCode.Utils.Effort
  alias ClaudeCode.Utils.Model

  @name "effort"
  @description "Set effort level for model usage"
  @argument_hint "[low|medium|high|max|auto]"
  @type_tag :local_jsx

  @valid_levels ~w(low medium high max)
  @help_args ~w(help -h --help)
  @help_text """
  Usage: /effort [low|medium|high|max|auto]

  Effort levels:
  - low: Quick, straightforward implementation
  - medium: Balanced approach with standard testing
  - high: Comprehensive implementation with extensive testing
  - max: Maximum capability with deepest reasoning (Opus 4.6 only)
  - auto: Use the default effort level for your model
  """

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec argument_hint() :: String.t()
  def argument_hint, do: @argument_hint

  @spec type() :: atom()
  def type, do: @type_tag

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the effort command.

  Returns `{:ok, message}` or `{:error, message}`.
  """
  @spec call(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def call(args \\ "", _opts \\ []) do
    trimmed = String.trim(args || "")
    normalized = String.downcase(trimmed)

    cond do
      normalized in @help_args ->
        {:ok, String.trim(@help_text)}

      normalized in ["", "current", "status"] ->
        show_current()

      normalized in ["auto", "unset"] ->
        unset_effort_level()

      normalized in @valid_levels ->
        set_effort_value(normalized)

      true ->
        {:error,
         "Invalid argument: #{trimmed}. Valid options are: low, medium, high, max, auto"}
    end
  end

  # ── Show current effort ────────────────────────────────────────────────────

  @spec show_current() :: {:ok, String.t()}
  defp show_current do
    state = Store.get_state()
    app_effort = Map.get(state, :effort_value)
    model = state.main_loop_model || Model.default_main_loop_model_setting()

    env_override = Effort.env_override()

    message =
      cond do
        env_override == :none ->
          # CLAUDE_CODE_EFFORT_LEVEL="" → explicitly cleared
          level = Effort.displayed_level(model, app_effort)
          "Effort level: auto (currently #{level})"

        env_override != nil ->
          desc = Effort.value_description(env_override)
          "Current effort level: #{env_override} (#{desc})"

        app_effort == nil ->
          level = Effort.displayed_level(model, nil)
          "Effort level: auto (currently #{level})"

        true ->
          desc = Effort.value_description(app_effort)
          "Current effort level: #{app_effort} (#{desc})"
      end

    {:ok, message}
  end

  # ── Set effort level ───────────────────────────────────────────────────────

  @spec set_effort_value(String.t()) :: {:ok, String.t()}
  defp set_effort_value(level) do
    # Persist to userSettings (session-only levels like "auto" are not saved)
    persist_result = Config.set(:effort_level, level)

    # Warn if env var conflicts
    env_override = Effort.env_override()

    message =
      case persist_result do
        {:error, reason} ->
          "Failed to set effort level: #{inspect(reason)}"

        :ok ->
          # Update app state so the change takes effect immediately
          Store.update_state(fn s -> Map.put(s, :effort_value, level) end)

          if env_override != nil and env_override != :none and env_override != level do
            env_raw = System.get_env("CLAUDE_CODE_EFFORT_LEVEL")
            "CLAUDE_CODE_EFFORT_LEVEL=#{env_raw} overrides this session — clear it and #{level} takes over"
          else
            desc = Effort.value_description(level)
            "Set effort level to #{level}: #{desc}"
          end
      end

    {:ok, message}
  end

  # ── Unset effort level ─────────────────────────────────────────────────────

  @spec unset_effort_level() :: {:ok, String.t()}
  defp unset_effort_level do
    Config.save_global_config(fn config -> Map.put(config, :effort_level, nil) end)
    Store.update_state(fn s -> Map.put(s, :effort_value, nil) end)

    env_override = Effort.env_override()

    message =
      if env_override != nil and env_override != :none do
        env_raw = System.get_env("CLAUDE_CODE_EFFORT_LEVEL")
        "Cleared effort from settings, but CLAUDE_CODE_EFFORT_LEVEL=#{env_raw} still controls this session"
      else
        "Effort level set to auto"
      end

    {:ok, message}
  end
end
