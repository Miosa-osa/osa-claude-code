defmodule ClaudeCode.Utils.Hooks.HooksSettings do
  @moduledoc """
  Hook configuration queries, display helpers, and grouping utilities.

  Ported from: src/utils/hooks/hooksSettings.ts

  This module provides:
  - `get_all_hooks/1` — collects all active hooks from settings files and the
    session store, respecting the `allowManagedHooksOnly` policy flag.
  - `get_hooks_for_event/2` — filters hooks by event.
  - Display-string helpers for hook sources and events.
  - `sort_matchers_by_priority/3` — sorts matchers by settings-source priority.

  ## Hook sources

  | Source         | Description                                      |
  |----------------|--------------------------------------------------|
  | `:user_settings` | `~/.claude/settings.json`                      |
  | `:project_settings` | `.claude/settings.json` in the project root |
  | `:local_settings` | `.claude/settings.local.json` (gitignored)   |
  | `:plugin_hook`  | Hooks registered by plugins                     |
  | `:session_hook` | In-memory hooks for the current session         |
  | `:builtin_hook` | Built-in hooks registered internally            |

  ## IndividualHookConfig

  The normalised form that every hook is reduced to:

  ```elixir
  %{
    event: "PreToolUse",
    config: hook_command,
    matcher: "Bash",      # nil for events without matchers
    source: :user_settings,
    plugin_name: nil      # set for :plugin_hook sources
  }
  ```
  """

  @type hook_source ::
          :user_settings
          | :project_settings
          | :local_settings
          | :policy_settings
          | :plugin_hook
          | :session_hook
          | :builtin_hook

  @type individual_hook_config :: %{
          event: String.t(),
          config: map(),
          matcher: String.t() | nil,
          source: hook_source(),
          plugin_name: String.t() | nil
        }

  @editable_sources [:user_settings, :project_settings, :local_settings]

  # ── Equality check ─────────────────────────────────────────────────────────

  @doc """
  Returns true if two hook commands are equal in identity (command/prompt
  content and `if` condition).  Timeout is intentionally not compared.
  """
  @spec hook_equal?(map(), map()) :: boolean()
  def hook_equal?(a, b) do
    same_type = Map.get(a, :type) == Map.get(b, :type)
    same_if = (Map.get(a, :if) || "") == (Map.get(b, :if) || "")

    same_type and same_if and
      case Map.get(a, :type) do
        "command" ->
          a.command == b.command and
            (Map.get(a, :shell) || "bash") == (Map.get(b, :shell) || "bash")

        "prompt" ->
          Map.get(a, :prompt) == Map.get(b, :prompt)

        "agent" ->
          Map.get(a, :prompt) == Map.get(b, :prompt)

        "http" ->
          Map.get(a, :url) == Map.get(b, :url)

        "function" ->
          # Function hooks have no stable identifier
          false

        _ ->
          false
      end
  end

  @doc "Returns the display text for a hook command."
  @spec get_hook_display_text(map()) :: String.t()
  def get_hook_display_text(hook) do
    if Map.get(hook, :status_message) do
      hook.status_message
    else
      case Map.get(hook, :type) do
        "command" -> Map.get(hook, :command, "")
        "prompt" -> Map.get(hook, :prompt, "")
        "agent" -> Map.get(hook, :prompt, "")
        "http" -> Map.get(hook, :url, "")
        "callback" -> "callback"
        "function" -> "function"
        _ -> ""
      end
    end
  end

  # ── Collecting hooks ───────────────────────────────────────────────────────

  @doc """
  Returns all active `IndividualHookConfig` maps for the given app state.

  Respects the `allow_managed_hooks_only` policy flag — when set, no hooks
  from user / project / local settings are returned.
  """
  @spec get_all_hooks(map()) :: [individual_hook_config()]
  def get_all_hooks(app_state) do
    hooks = []

    policy = get_settings_for_source(:policy_settings)
    restricted = policy && Map.get(policy, :allow_managed_hooks_only) == true

    hooks =
      if not restricted do
        seen_files = MapSet.new()

        {more_hooks, _seen} =
          Enum.reduce(@editable_sources, {[], seen_files}, fn source, {acc, seen} ->
            file_path = get_settings_file_path_for_source(source)

            resolved = if file_path, do: Path.expand(file_path), else: nil

            if resolved && MapSet.member?(seen, resolved) do
              {acc, seen}
            else
              new_seen = if resolved, do: MapSet.put(seen, resolved), else: seen
              source_settings = get_settings_for_source(source)

              if source_settings && Map.get(source_settings, :hooks) do
                more =
                  source_settings.hooks
                  |> Enum.flat_map(fn {event, matchers} ->
                    matchers
                    |> List.wrap()
                    |> Enum.flat_map(fn matcher ->
                      matcher.hooks
                      |> List.wrap()
                      |> Enum.map(fn hook_command ->
                        %{
                          event: event,
                          config: hook_command,
                          matcher: Map.get(matcher, :matcher),
                          source: source,
                          plugin_name: nil
                        }
                      end)
                    end)
                  end)

                {acc ++ more, new_seen}
              else
                {acc, new_seen}
              end
            end
          end)

        hooks ++ more_hooks
      else
        hooks
      end

    # Session hooks
    session_id = get_session_id()
    session_hook_map = ClaudeCode.Utils.Hooks.SessionHooks.get_session_hooks(app_state, session_id)

    session_hooks =
      Enum.flat_map(session_hook_map, fn {event, matchers} ->
        Enum.flat_map(matchers, fn matcher ->
          Enum.map(matcher.hooks, fn hook_command ->
            %{
              event: event,
              config: hook_command,
              matcher: Map.get(matcher, :matcher),
              source: :session_hook,
              plugin_name: nil
            }
          end)
        end)
      end)

    hooks ++ session_hooks
  end

  @doc "Returns hooks for a specific event."
  @spec get_hooks_for_event(map(), String.t()) :: [individual_hook_config()]
  def get_hooks_for_event(app_state, event) do
    app_state
    |> get_all_hooks()
    |> Enum.filter(&(&1.event == event))
  end

  # ── Display strings ────────────────────────────────────────────────────────

  @doc "Returns the long description display string for a hook source."
  @spec hook_source_description_display_string(hook_source()) :: String.t()
  def hook_source_description_display_string(:user_settings),
    do: "User settings (~/.claude/settings.json)"

  def hook_source_description_display_string(:project_settings),
    do: "Project settings (.claude/settings.json)"

  def hook_source_description_display_string(:local_settings),
    do: "Local settings (.claude/settings.local.json)"

  def hook_source_description_display_string(:plugin_hook),
    do: "Plugin hooks (~/.claude/plugins/*/hooks/hooks.json)"

  def hook_source_description_display_string(:session_hook),
    do: "Session hooks (in-memory, temporary)"

  def hook_source_description_display_string(:builtin_hook),
    do: "Built-in hooks (registered internally by Claude Code)"

  def hook_source_description_display_string(other), do: Atom.to_string(other)

  @doc "Returns the header display string for a hook source (used in UI headers)."
  @spec hook_source_header_display_string(hook_source()) :: String.t()
  def hook_source_header_display_string(:user_settings), do: "User Settings"
  def hook_source_header_display_string(:project_settings), do: "Project Settings"
  def hook_source_header_display_string(:local_settings), do: "Local Settings"
  def hook_source_header_display_string(:plugin_hook), do: "Plugin Hooks"
  def hook_source_header_display_string(:session_hook), do: "Session Hooks"
  def hook_source_header_display_string(:builtin_hook), do: "Built-in Hooks"
  def hook_source_header_display_string(other), do: Atom.to_string(other)

  @doc "Returns the inline (compact) display string for a hook source."
  @spec hook_source_inline_display_string(hook_source()) :: String.t()
  def hook_source_inline_display_string(:user_settings), do: "User"
  def hook_source_inline_display_string(:project_settings), do: "Project"
  def hook_source_inline_display_string(:local_settings), do: "Local"
  def hook_source_inline_display_string(:plugin_hook), do: "Plugin"
  def hook_source_inline_display_string(:session_hook), do: "Session"
  def hook_source_inline_display_string(:builtin_hook), do: "Built-in"
  def hook_source_inline_display_string(other), do: Atom.to_string(other)

  # ── Sorting ────────────────────────────────────────────────────────────────

  @doc """
  Sorts hook matchers by the highest-priority source they contain.

  Priority is determined by the position of the source in `@editable_sources`
  (lower index = higher priority).  Plugin and built-in hooks always get the
  lowest priority.
  """
  @spec sort_matchers_by_priority([String.t()], map(), String.t()) :: [String.t()]
  def sort_matchers_by_priority(matchers, hooks_by_event_and_matcher, selected_event) do
    source_priority =
      @editable_sources
      |> Enum.with_index()
      |> Map.new(fn {src, idx} -> {src, idx} end)

    get_source_priority = fn source ->
      case source do
        s when s in [:plugin_hook, :builtin_hook] -> 999
        s -> Map.get(source_priority, s, 999)
      end
    end

    Enum.sort(matchers, fn a, b ->
      a_hooks = get_in(hooks_by_event_and_matcher, [selected_event, a]) || []
      b_hooks = get_in(hooks_by_event_and_matcher, [selected_event, b]) || []

      a_sources = a_hooks |> Enum.map(& &1.source) |> Enum.uniq()
      b_sources = b_hooks |> Enum.map(& &1.source) |> Enum.uniq()

      a_best = a_sources |> Enum.map(get_source_priority) |> Enum.min(fn -> 999 end)
      b_best = b_sources |> Enum.map(get_source_priority) |> Enum.min(fn -> 999 end)

      if a_best != b_best do
        a_best <= b_best
      else
        a <= b
      end
    end)
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec get_settings_for_source(atom()) :: map() | nil
  defp get_settings_for_source(source) do
    ClaudeCode.Utils.Settings.get_for_source(source)
  rescue
    _ -> nil
  end

  @spec get_settings_file_path_for_source(atom()) :: String.t() | nil
  defp get_settings_file_path_for_source(source) do
    ClaudeCode.Utils.Settings.file_path_for_source(source)
  rescue
    _ -> nil
  end

  @spec get_session_id() :: String.t()
  defp get_session_id do
    ClaudeCode.Session.current_id()
  rescue
    _ -> ""
  end
end
