defmodule ClaudeCode.Tools.Config do
  @moduledoc """
  Read or write Claude Code configuration settings.

  Ported from: src/tools/ConfigTool/ConfigTool.ts

  Delegates all storage operations to `ClaudeCode.Utils.Config`, which manages
  the on-disk `~/.claude/settings.json` file and its in-memory ETS cache.

  ## Supported settings

  The tool accepts a free-form `setting` key (e.g. `"theme"`, `"model"`,
  `"verbose"`, `"autoCompactEnabled"`).  Settings that the config utility does
  not recognise are rejected with a helpful error.

  ## Permissions

  - GET operations (no `value` provided) are auto-approved.
  - SET operations require user confirmation.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Utils.Config

  # Settings known to this tool.  Mirrors the TypeScript `supportedSettings.ts`
  # allowlist.  Keys use the camelCase names the TS source uses; we also accept
  # the snake_case Elixir equivalents.
  @supported_settings ~w[
    theme
    model
    verbose
    autoCompactEnabled
    auto_compact_enabled
    showTurnDuration
    show_turn_duration
    diffTool
    diff_tool
    preferredNotifChannel
    preferred_notif_channel
    editorMode
    editor_mode
    maxTokenBudget
    max_token_budget
    todoFeatureEnabled
    todo_feature_enabled
  ]

  @impl ClaudeCode.Tool
  def name, do: "Config"

  @impl ClaudeCode.Tool
  def description do
    """
    Read or write Claude Code configuration settings (theme, model, etc.).

    Omit value to read the current setting.
    Provide value to update it.

    Supported settings include: theme, model, verbose, autoCompactEnabled,
    showTurnDuration, diffTool, preferredNotifChannel, editorMode, maxTokenBudget.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "setting" => %{
          "type" => "string",
          "description" =>
            "The setting key (e.g. \"theme\", \"model\", \"autoCompactEnabled\")"
        },
        "value" => %{
          "description" => "The new value. Omit to get the current value.",
          "type" => ["string", "boolean", "number"]
        }
      },
      "required" => ["setting"]
    }
  end

  @impl ClaudeCode.Tool
  def validate_input(%{"setting" => setting}, _ctx) when is_binary(setting) do
    if setting in @supported_settings do
      :ok
    else
      {:error, "Unknown setting: \"#{setting}\"", 1}
    end
  end

  def validate_input(_, _), do: {:error, "setting is required", 1}

  @impl ClaudeCode.Tool
  def check_permissions(%{"value" => _value} = params, _context) do
    setting = Map.get(params, "setting", "")
    value = Map.get(params, "value")
    {:ask, "Set #{setting} to #{inspect(value)}"}
  end

  def check_permissions(_params, _context), do: :allow

  @impl ClaudeCode.Tool
  def execute(%{"setting" => setting} = params, _context) do
    case Map.get(params, "value") do
      nil ->
        handle_get(setting)

      value ->
        handle_set(setting, value)
    end
  end

  @impl ClaudeCode.Tool
  def concurrency_safe?(_), do: true

  @impl ClaudeCode.Tool
  def read_only?(%{"value" => _}), do: false
  def read_only?(_), do: true

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def search_hint, do: "get or set Claude Code settings (theme, model, verbose)"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"setting" => s, "value" => v}), do: "#{s} = #{v}"
  def to_auto_classifier_input(%{"setting" => s}), do: s
  def to_auto_classifier_input(_), do: ""

  # ── Private ───────────────────────────────────────────────────────────────────

  defp handle_get(setting) do
    key = normalize_key(setting)

    config = Config.get_global_config()
    value =
      Map.get(config, key) ||
        try do
          Map.get(config, String.to_existing_atom(key))
        rescue
          ArgumentError -> nil
        end

    msg = "#{setting}: #{inspect(value)}"
    {:ok, ClaudeCode.Tool.ok_result(msg)}
  end

  defp handle_set(setting, raw_value) do
    key = normalize_key(setting)

    config = Config.get_global_config()
    previous =
      Map.get(config, key) ||
        try do
          Map.get(config, String.to_existing_atom(key))
        rescue
          ArgumentError -> nil
        end

    final_value = coerce_value(raw_value, previous)

    case Config.update_global_config(fn prev ->
           Map.put(prev, String.to_existing_atom(key), final_value)
         end) do
      :ok ->
        msg = "Set #{setting} = #{inspect(final_value)} (was: #{inspect(previous)})"
        {:ok, ClaudeCode.Tool.ok_result(msg)}

      {:error, reason} ->
        {:error, "Failed to update #{setting}: #{inspect(reason)}"}
    end
  end

  # Normalise camelCase keys to the snake_case atoms Config uses internally.
  defp normalize_key(key) do
    key
    |> Macro.underscore()
  end

  # Coerce string "true"/"false" to boolean when the existing value is a boolean.
  defp coerce_value(value, existing) when is_boolean(existing) and is_binary(value) do
    case String.downcase(String.trim(value)) do
      "true" -> true
      "false" -> false
      _ -> value
    end
  end

  defp coerce_value(value, _), do: value
end
