defmodule ClaudeCode.Utils.Hooks.HooksConfigManager do
  @moduledoc """
  Hook event metadata, grouping, and sorting utilities.

  Ported from: src/utils/hooks/hooksConfigManager.ts

  ## Hook events

  Every supported hook event name is defined here with its summary,
  description, and optional matcher metadata (the field to match on and
  its known values).

  `get_hook_event_metadata/1` accepts a list of tool names (to populate
  the `tool_name` matcher values for tool-scoped events) and returns a
  map of event name → metadata.  The result is cached (memoized) keyed
  on the sorted, joined tool-name list.

  ## Grouping

  `group_hooks_by_event_and_matcher/2` returns a nested map:

      %{"PreToolUse" => %{"Bash" => [hook_config, ...]}, ...}

  For events without matchers the inner key is always `""`.

  ## Sorting

  `get_sorted_matchers_for_event/2` returns matcher keys sorted by
  `HooksSettings.sort_matchers_by_priority/3`.
  """

  alias ClaudeCode.Utils.Hooks.HooksSettings

  # Cached metadata keyed on sorted-joined tool names string.
  # Using a module-level ETS table for memoization.
  @table :hooks_event_metadata_cache

  # ── Types ─────────────────────────────────────────────────────────────────

  @type matcher_metadata :: %{
          field_to_match: String.t(),
          values: [String.t()]
        }

  @type hook_event_metadata :: %{
          summary: String.t(),
          description: String.t(),
          matcher_metadata: matcher_metadata() | nil
        }

  # ── Memoized metadata ───────────────────────────────────────────────────────

  @doc """
  Returns the hook event metadata map for the given tool names.

  The result is memoized keyed on the sorted, comma-joined tool name list
  so that callers passing a fresh list each render hit the cache.
  """
  @spec get_hook_event_metadata([String.t()]) :: %{String.t() => hook_event_metadata()}
  def get_hook_event_metadata(tool_names) do
    key = tool_names |> Enum.sort() |> Enum.join(",")

    case :ets.info(@table) do
      :undefined ->
        :ets.new(@table, [:named_table, :public, :set])
        build_and_cache(key, tool_names)

      _ ->
        case :ets.lookup(@table, key) do
          [{^key, metadata}] -> metadata
          [] -> build_and_cache(key, tool_names)
        end
    end
  rescue
    _ -> build_metadata(tool_names)
  end

  # ── Grouping ─────────────────────────────────────────────────────────────

  @doc """
  Groups hooks by event and matcher key.

  Returns a nested map `%{event => %{matcher_key => [individual_hook_config]}}`.
  For events without matchers the matcher key is `""`.

  Includes both settings-file hooks (via `HooksSettings.get_all_hooks/1`) and
  registered (plugin/builtin) hooks.
  """
  @spec group_hooks_by_event_and_matcher(map(), [String.t()]) ::
          %{String.t() => %{String.t() => [map()]}}
  def group_hooks_by_event_and_matcher(app_state, tool_names) do
    metadata = get_hook_event_metadata(tool_names)

    # Start with empty groups for all known events
    initial =
      Map.new(Map.keys(metadata), fn event -> {event, %{}} end)

    # Populate from settings-file hooks
    grouped =
      HooksSettings.get_all_hooks(app_state)
      |> Enum.reduce(initial, fn hook, acc ->
        event = hook.event
        event_group = Map.get(acc, event)

        if is_nil(event_group) do
          acc
        else
          event_meta = Map.get(metadata, event)
          matcher_key =
            if not is_nil(event_meta) and not is_nil(event_meta.matcher_metadata) do
              hook.matcher || ""
            else
              ""
            end

          updated_group =
            Map.update(event_group, matcher_key, [hook], &(&1 ++ [hook]))

          Map.put(acc, event, updated_group)
        end
      end)

    # Populate from registered (plugin/builtin) hooks
    registered = get_registered_hooks()

    if is_nil(registered) do
      grouped
    else
      Enum.reduce(registered, grouped, fn {event, matchers}, acc ->
        event_group = Map.get(acc, event)

        if is_nil(event_group) do
          acc
        else
          updated_group =
            Enum.reduce(matchers, event_group, fn matcher, eg ->
              matcher_key = Map.get(matcher, :matcher) || ""

              hooks_to_add =
                if Map.has_key?(matcher, :plugin_root) do
                  Enum.map(matcher.hooks, fn hook ->
                    %{
                      event: event,
                      config: hook,
                      matcher: Map.get(matcher, :matcher),
                      source: :plugin_hook,
                      plugin_name: Map.get(matcher, :plugin_id)
                    }
                  end)
                else
                  # Builtin hooks — only exposed when ANT user type
                  if System.get_env("USER_TYPE") == "ant" do
                    Enum.map(matcher.hooks, fn _hook ->
                      %{
                        event: event,
                        config: %{type: "command", command: "[ANT-ONLY] Built-in Hook"},
                        matcher: Map.get(matcher, :matcher),
                        source: :builtin_hook,
                        plugin_name: nil
                      }
                    end)
                  else
                    []
                  end
                end

              if hooks_to_add != [] do
                Map.update(eg, matcher_key, hooks_to_add, &(&1 ++ hooks_to_add))
              else
                eg
              end
            end)

          Map.put(acc, event, updated_group)
        end
      end)
    end
  end

  @doc """
  Returns sorted matcher keys for a specific event from a pre-grouped map.
  """
  @spec get_sorted_matchers_for_event(%{String.t() => %{String.t() => [map()]}}, String.t()) ::
          [String.t()]
  def get_sorted_matchers_for_event(hooks_by_event_and_matcher, event) do
    matchers = Map.keys(Map.get(hooks_by_event_and_matcher, event, %{}))
    HooksSettings.sort_matchers_by_priority(matchers, hooks_by_event_and_matcher, event)
  end

  @doc """
  Returns the hooks for a specific event and matcher key from a pre-grouped map.

  For events without matchers, pass `nil` as `matcher`.
  """
  @spec get_hooks_for_matcher(%{String.t() => %{String.t() => [map()]}}, String.t(), String.t() | nil) ::
          [map()]
  def get_hooks_for_matcher(hooks_by_event_and_matcher, event, matcher) do
    matcher_key = matcher || ""
    get_in(hooks_by_event_and_matcher, [event, matcher_key]) || []
  end

  @doc """
  Returns the matcher metadata for a specific event (field name and known values).
  """
  @spec get_matcher_metadata(String.t(), [String.t()]) :: matcher_metadata() | nil
  def get_matcher_metadata(event, tool_names) do
    metadata = get_hook_event_metadata(tool_names)
    get_in(metadata, [event, :matcher_metadata])
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec build_and_cache(String.t(), [String.t()]) :: %{String.t() => hook_event_metadata()}
  defp build_and_cache(key, tool_names) do
    metadata = build_metadata(tool_names)
    :ets.insert(@table, {key, metadata})
    metadata
  end

  @spec build_metadata([String.t()]) :: %{String.t() => hook_event_metadata()}
  defp build_metadata(tool_names) do
    %{
      "PreToolUse" => %{
        summary: "Before tool execution",
        description:
          "Input to command is JSON of tool call arguments.\nExit code 0 - stdout/stderr not shown\nExit code 2 - show stderr to model and block tool call\nOther exit codes - show stderr to user only but continue with tool call",
        matcher_metadata: %{field_to_match: "tool_name", values: tool_names}
      },
      "PostToolUse" => %{
        summary: "After tool execution",
        description:
          "Input to command is JSON with fields \"inputs\" (tool call arguments) and \"response\" (tool call response).\nExit code 0 - stdout shown in transcript mode (ctrl+o)\nExit code 2 - show stderr to model immediately\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "tool_name", values: tool_names}
      },
      "PostToolUseFailure" => %{
        summary: "After tool execution fails",
        description:
          "Input to command is JSON with tool_name, tool_input, tool_use_id, error, error_type, is_interrupt, and is_timeout.\nExit code 0 - stdout shown in transcript mode (ctrl+o)\nExit code 2 - show stderr to model immediately\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "tool_name", values: tool_names}
      },
      "PermissionDenied" => %{
        summary: "After auto mode classifier denies a tool call",
        description:
          "Input to command is JSON with tool_name, tool_input, tool_use_id, and reason.\nReturn {\"hookSpecificOutput\":{\"hookEventName\":\"PermissionDenied\",\"retry\":true}} to tell the model it may retry.\nExit code 0 - stdout shown in transcript mode (ctrl+o)\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "tool_name", values: tool_names}
      },
      "Notification" => %{
        summary: "When notifications are sent",
        description:
          "Input to command is JSON with notification message and type.\nExit code 0 - stdout/stderr not shown\nOther exit codes - show stderr to user only",
        matcher_metadata: %{
          field_to_match: "notification_type",
          values: [
            "permission_prompt",
            "idle_prompt",
            "auth_success",
            "elicitation_dialog",
            "elicitation_complete",
            "elicitation_response"
          ]
        }
      },
      "UserPromptSubmit" => %{
        summary: "When the user submits a prompt",
        description:
          "Input to command is JSON with original user prompt text.\nExit code 0 - stdout shown to Claude\nExit code 2 - block processing, erase original prompt, and show stderr to user only\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      },
      "SessionStart" => %{
        summary: "When a new session is started",
        description:
          "Input to command is JSON with session start source.\nExit code 0 - stdout shown to Claude\nBlocking errors are ignored\nOther exit codes - show stderr to user only",
        matcher_metadata: %{
          field_to_match: "source",
          values: ["startup", "resume", "clear", "compact"]
        }
      },
      "Stop" => %{
        summary: "Right before Claude concludes its response",
        description:
          "Exit code 0 - stdout/stderr not shown\nExit code 2 - show stderr to model and continue conversation\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      },
      "StopFailure" => %{
        summary: "When the turn ends due to an API error",
        description:
          "Fires instead of Stop when an API error (rate limit, auth failure, etc.) ended the turn. Fire-and-forget — hook output and exit codes are ignored.",
        matcher_metadata: %{
          field_to_match: "error",
          values: [
            "rate_limit",
            "authentication_failed",
            "billing_error",
            "invalid_request",
            "server_error",
            "max_output_tokens",
            "unknown"
          ]
        }
      },
      "SubagentStart" => %{
        summary: "When a subagent (Agent tool call) is started",
        description:
          "Input to command is JSON with agent_id and agent_type.\nExit code 0 - stdout shown to subagent\nBlocking errors are ignored\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "agent_type", values: []}
      },
      "SubagentStop" => %{
        summary: "Right before a subagent (Agent tool call) concludes its response",
        description:
          "Input to command is JSON with agent_id, agent_type, and agent_transcript_path.\nExit code 0 - stdout/stderr not shown\nExit code 2 - show stderr to subagent and continue having it run\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "agent_type", values: []}
      },
      "PreCompact" => %{
        summary: "Before conversation compaction",
        description:
          "Input to command is JSON with compaction details.\nExit code 0 - stdout appended as custom compact instructions\nExit code 2 - block compaction\nOther exit codes - show stderr to user only but continue with compaction",
        matcher_metadata: %{field_to_match: "trigger", values: ["manual", "auto"]}
      },
      "PostCompact" => %{
        summary: "After conversation compaction",
        description:
          "Input to command is JSON with compaction details and the summary.\nExit code 0 - stdout shown to user\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "trigger", values: ["manual", "auto"]}
      },
      "SessionEnd" => %{
        summary: "When a session is ending",
        description:
          "Input to command is JSON with session end reason.\nExit code 0 - command completes successfully\nOther exit codes - show stderr to user only",
        matcher_metadata: %{
          field_to_match: "reason",
          values: ["clear", "logout", "prompt_input_exit", "other"]
        }
      },
      "PermissionRequest" => %{
        summary: "When a permission dialog is displayed",
        description:
          "Input to command is JSON with tool_name, tool_input, and tool_use_id.\nOutput JSON with hookSpecificOutput containing decision to allow or deny.\nExit code 0 - use hook decision if provided\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "tool_name", values: tool_names}
      },
      "Setup" => %{
        summary: "Repo setup hooks for init and maintenance",
        description:
          "Input to command is JSON with trigger (init or maintenance).\nExit code 0 - stdout shown to Claude\nBlocking errors are ignored\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "trigger", values: ["init", "maintenance"]}
      },
      "TeammateIdle" => %{
        summary: "When a teammate is about to go idle",
        description:
          "Input to command is JSON with teammate_name and team_name.\nExit code 0 - stdout/stderr not shown\nExit code 2 - show stderr to teammate and prevent idle (teammate continues working)\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      },
      "TaskCreated" => %{
        summary: "When a task is being created",
        description:
          "Input to command is JSON with task_id, task_subject, task_description, teammate_name, and team_name.\nExit code 0 - stdout/stderr not shown\nExit code 2 - show stderr to model and prevent task creation\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      },
      "TaskCompleted" => %{
        summary: "When a task is being marked as completed",
        description:
          "Input to command is JSON with task_id, task_subject, task_description, teammate_name, and team_name.\nExit code 0 - stdout/stderr not shown\nExit code 2 - show stderr to model and prevent task completion\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      },
      "Elicitation" => %{
        summary: "When an MCP server requests user input (elicitation)",
        description:
          "Input to command is JSON with mcp_server_name, message, and requested_schema.\nOutput JSON with hookSpecificOutput containing action (accept/decline/cancel) and optional content.\nExit code 0 - use hook response if provided\nExit code 2 - deny the elicitation\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "mcp_server_name", values: []}
      },
      "ElicitationResult" => %{
        summary: "After a user responds to an MCP elicitation",
        description:
          "Input to command is JSON with mcp_server_name, action, content, mode, and elicitation_id.\nOutput JSON with hookSpecificOutput containing optional action and content to override the response.\nExit code 0 - use hook response if provided\nExit code 2 - block the response (action becomes decline)\nOther exit codes - show stderr to user only",
        matcher_metadata: %{field_to_match: "mcp_server_name", values: []}
      },
      "ConfigChange" => %{
        summary: "When configuration files change during a session",
        description:
          "Input to command is JSON with source (user_settings, project_settings, local_settings, policy_settings, skills) and file_path.\nExit code 0 - allow the change\nExit code 2 - block the change from being applied to the session\nOther exit codes - show stderr to user only",
        matcher_metadata: %{
          field_to_match: "source",
          values: [
            "user_settings",
            "project_settings",
            "local_settings",
            "policy_settings",
            "skills"
          ]
        }
      },
      "InstructionsLoaded" => %{
        summary: "When an instruction file (CLAUDE.md or rule) is loaded",
        description:
          "Input to command is JSON with file_path, memory_type (User, Project, Local, Managed), load_reason (session_start, nested_traversal, path_glob_match, include, compact), globs (optional), trigger_file_path (optional), and parent_file_path (optional).\nExit code 0 - command completes successfully\nOther exit codes - show stderr to user only\nThis hook is observability-only and does not support blocking.",
        matcher_metadata: %{
          field_to_match: "load_reason",
          values: [
            "session_start",
            "nested_traversal",
            "path_glob_match",
            "include",
            "compact"
          ]
        }
      },
      "WorktreeCreate" => %{
        summary: "Create an isolated worktree for VCS-agnostic isolation",
        description:
          "Input to command is JSON with name (suggested worktree slug).\nStdout should contain the absolute path to the created worktree directory.\nExit code 0 - worktree created successfully\nOther exit codes - worktree creation failed",
        matcher_metadata: nil
      },
      "WorktreeRemove" => %{
        summary: "Remove a previously created worktree",
        description:
          "Input to command is JSON with worktree_path (absolute path to worktree).\nExit code 0 - worktree removed successfully\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      },
      "CwdChanged" => %{
        summary: "After the working directory changes",
        description:
          "Input to command is JSON with old_cwd and new_cwd.\nCLAUDE_ENV_FILE is set — write bash exports there to apply env to subsequent BashTool commands.\nHook output can include hookSpecificOutput.watchPaths (array of absolute paths) to register with the FileChanged watcher.\nExit code 0 - command completes successfully\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      },
      "FileChanged" => %{
        summary: "When a watched file changes",
        description:
          "Input to command is JSON with file_path and event (change, add, unlink).\nCLAUDE_ENV_FILE is set — write bash exports there to apply env to subsequent BashTool commands.\nThe matcher field specifies filenames to watch in the current directory (e.g. \".envrc|.env\").\nHook output can include hookSpecificOutput.watchPaths (array of absolute paths) to dynamically update the watch list.\nExit code 0 - command completes successfully\nOther exit codes - show stderr to user only",
        matcher_metadata: nil
      }
    }
  end

  @spec get_registered_hooks() :: map() | nil
  defp get_registered_hooks do
    ClaudeCode.Bootstrap.State.get_registered_hooks()
  rescue
    _ -> nil
  end
end
