defmodule ClaudeCode.Commands.Hooks do
  @moduledoc """
  `/hooks` — view and configure hook settings for tool events.

  Ported from:
    src/commands/hooks/index.ts
    src/commands/hooks/hooks.tsx

  ## Behaviour

  The command reads the current hook configuration from settings and returns
  the hook list grouped by event type.  Tool names are also returned so the
  UI can offer auto-completion when the user creates a new hook.

  In the TS source `<HooksConfigMenu>` renders an interactive Ink menu.
  In this Elixir port `call/1` returns structured data that the CLI layer
  can render as a table or interactive prompt.

  ## Hook configuration format

  Hooks are stored under the `hooks` key in `~/.claude/settings.json`:

  ```json
  {
    "hooks": {
      "PreToolUse": [{ "matcher": "Bash", "hooks": [{ "type": "command", "command": "..." }] }],
      "PostToolUse": [...],
      "Notification": [...],
      "Stop": [...]
    }
  }
  ```

  Each hook entry has:
    * `matcher`  — tool name pattern to match (empty = all tools)
    * `hooks`    — list of hook definitions with `type` and `command`
  """

  alias ClaudeCode.Utils.Config

  @name "hooks"
  @description "View hook configurations for tool events"
  @type_tag :local_jsx
  @immediate true

  # Valid lifecycle events (mirrors the TS HookEvent union)
  @hook_events ~w(PreToolUse PostToolUse Notification Stop UserPromptSubmit)

  # ── Metadata ──────────────────────────────────────────────────────────────

  @spec name() :: String.t()
  def name, do: @name

  @spec description() :: String.t()
  def description, do: @description

  @spec type() :: atom()
  def type, do: @type_tag

  @spec immediate?() :: boolean()
  def immediate?, do: @immediate

  # ── Implementation ────────────────────────────────────────────────────────

  @doc """
  Execute the hooks command.

  `tool_names` is the list of available tool names for the current session
  (used by the UI for auto-completion suggestions).

  Returns:
    * `:hooks` — map of event_name → list of hook matchers from the config
    * `:tool_names` — list of registered tool names
    * `:valid_events` — the supported lifecycle event names
  """
  @spec call([String.t()], keyword()) :: {:ok, map()}
  def call(tool_names \\ [], _opts \\ []) do
    config = Config.get_global_config()
    raw_hooks = Map.get(config, :hooks, %{})

    # Normalise: string keys → atoms where known, unknown kept as-is
    hooks =
      Enum.reduce(@hook_events, %{}, fn event, acc ->
        entries = Map.get(raw_hooks, event, [])
        Map.put(acc, event, entries)
      end)

    {:ok,
     %{
       hooks: hooks,
       tool_names: tool_names,
       valid_events: @hook_events
     }}
  end

  @doc """
  Add or update a hook for the given event.

  `event`   — one of `@hook_events`
  `matcher` — tool name to match, or `""` for all tools
  `hook_def` — map with at minimum `%{type: "command", command: "..."}`
  """
  @spec add_hook(String.t(), String.t(), map()) :: :ok | {:error, String.t()}
  def add_hook(event, matcher, hook_def)
      when event in @hook_events do
    Config.save_global_config(fn config ->
      hooks = Map.get(config, :hooks, %{})
      event_hooks = Map.get(hooks, event, [])

      # Find existing entry for this matcher or create a new one
      {updated_event_hooks, found} =
        Enum.map_reduce(event_hooks, false, fn entry, acc ->
          if Map.get(entry, "matcher") == matcher do
            existing_hooks = Map.get(entry, "hooks", [])
            {Map.put(entry, "hooks", existing_hooks ++ [hook_def]), true}
          else
            {entry, acc}
          end
        end)

      final_hooks =
        if found do
          updated_event_hooks
        else
          updated_event_hooks ++ [%{"matcher" => matcher, "hooks" => [hook_def]}]
        end

      Map.put(config, :hooks, Map.put(hooks, event, final_hooks))
    end)

    :ok
  end

  def add_hook(event, _matcher, _hook_def) do
    {:error, "Unknown hook event #{inspect(event)}. Valid events: #{Enum.join(@hook_events, ", ")}"}
  end

  @doc """
  Remove a specific hook command from the given event + matcher pair.

  If after removal the matcher has no hooks left, the matcher entry is
  also removed.
  """
  @spec remove_hook(String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def remove_hook(event, matcher, command) when event in @hook_events do
    Config.save_global_config(fn config ->
      hooks = Map.get(config, :hooks, %{})
      event_hooks = Map.get(hooks, event, [])

      updated_event_hooks =
        event_hooks
        |> Enum.map(fn entry ->
          if Map.get(entry, "matcher") == matcher do
            remaining =
              Map.get(entry, "hooks", [])
              |> Enum.reject(fn h -> Map.get(h, "command") == command end)

            Map.put(entry, "hooks", remaining)
          else
            entry
          end
        end)
        # Drop empty matcher entries
        |> Enum.reject(fn entry -> Map.get(entry, "hooks", []) == [] end)

      Map.put(config, :hooks, Map.put(hooks, event, updated_event_hooks))
    end)

    :ok
  end

  def remove_hook(event, _matcher, _command) do
    {:error, "Unknown hook event #{inspect(event)}."}
  end

  @doc "Return the list of valid hook lifecycle event names."
  @spec valid_events() :: [String.t()]
  def valid_events, do: @hook_events
end
