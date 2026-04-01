defmodule ClaudeCode.Hooks.ToolHooks do
  @moduledoc """
  Tool composition and merging hooks.

  Ports the following TypeScript hooks:
  - useMergedTools.ts — assembles the full tool pool (built-in + MCP + extra)
  - useMergedClients.ts — merges initial MCP clients with dynamically discovered ones
  - useMergedCommands.ts — merges slash-command lists (initial + MCP)
  - useManagePlugins.ts — plugin loading, delisting, flagging, refresh
  - useSkillsChange.ts — watches skill files + GrowthBook for command list refresh
  - useDiffData.ts — computes per-turn file diff summaries
  - useTurnDiffs.ts — processes message list into turn-level diff summaries
  - useDiffInIDE.ts — opens diffs in the IDE
  - fileSuggestions.ts — file-index-backed autocomplete suggestions
  - unifiedSuggestions.ts — fused file/MCP/agent suggestion source

  In Elixir:
  - Tool assembly is a pure function in `ClaudeCode.ToolRegistry`
  - MCP client lists are managed by `ClaudeCode.MCP.Supervisor`
  - Commands are in `ClaudeCode.Commands`
  - Plugin management is in `ClaudeCode.Utils.Plugins`
  - Diff computation is a pure function over message lists
  - File suggestions use an ETS-backed file index
  """

  require Logger

  # ---------------------------------------------------------------------------
  # useMergedClients — merge MCP client lists
  # ---------------------------------------------------------------------------

  @doc """
  Merges two MCP client lists, deduplicating by name. Initial clients take
  precedence in deduplication order.

  Replaces: mergeClients() from useMergedClients.ts
  """
  @spec merge_clients(
          initial :: [map()] | nil,
          dynamic :: [map()] | nil
        ) :: [map()]
  def merge_clients(nil, nil), do: []
  def merge_clients(initial, nil), do: initial || []
  def merge_clients(nil, dynamic), do: dynamic || []

  def merge_clients(initial, dynamic) when dynamic == [], do: initial

  def merge_clients(initial, dynamic) do
    all = initial ++ dynamic
    Enum.uniq_by(all, & &1.name)
  end

  # ---------------------------------------------------------------------------
  # useMergedCommands — merge slash-command lists
  # ---------------------------------------------------------------------------

  @doc """
  Merges initial commands with MCP-provided commands, deduplicating by name.

  Replaces: useMergedCommands.ts
  """
  @spec merge_commands(
          initial :: [map()],
          mcp_commands :: [map()]
        ) :: [map()]
  def merge_commands(initial, []), do: initial

  def merge_commands(initial, mcp_commands) do
    all = initial ++ mcp_commands
    Enum.uniq_by(all, & &1.name)
  end

  # ---------------------------------------------------------------------------
  # useMergedTools — full tool pool assembly
  # ---------------------------------------------------------------------------

  @doc """
  Assembles the full tool pool for a REPL session.

  Combines built-in tools with MCP tools and extra tools, applying deny rules
  and deduplication via `ClaudeCode.ToolRegistry.assemble_tool_pool/2`.

  Replaces: useMergedTools.ts
  """
  @spec assemble_tools(
          initial_tools :: [map()],
          mcp_tools :: [map()],
          permission_context :: map()
        ) :: [map()]
  def assemble_tools(initial_tools, mcp_tools, permission_context) do
    assembled = ClaudeCode.ToolRegistry.assemble_tool_pool(permission_context, mcp_tools)
    ClaudeCode.Utils.ToolPool.merge_and_filter_tools(initial_tools, assembled, permission_context.mode)
  end

  # ---------------------------------------------------------------------------
  # useManagePlugins — plugin management
  # ---------------------------------------------------------------------------

  @doc """
  Loads all plugins on session start:
  1. Loads and validates plugins from disk
  2. Runs delisting enforcement (blocklist check)
  3. Surfaces flagged-plugin notifications
  4. Populates plugin state

  Returns `{:ok, plugin_state}` or `{:error, reason}`.

  Replaces: useManagePlugins.ts (mount phase)
  """
  @spec load_all_plugins(session_id :: String.t()) ::
          {:ok, map()} | {:error, term()}
  def load_all_plugins(session_id) do
    with {:ok, plugins} <- ClaudeCode.Utils.Plugins.Loader.load_all_plugins(),
         :ok <- ClaudeCode.Utils.Plugins.Blocklist.detect_and_uninstall_delisted(plugins),
         {:ok, agents} <- ClaudeCode.Utils.Plugins.Agents.load_plugin_agents(plugins),
         {:ok, commands} <- ClaudeCode.Utils.Plugins.Commands.get_plugin_commands(plugins),
         {:ok, hooks} <- ClaudeCode.Utils.Plugins.Hooks.load_plugin_hooks(plugins),
         {:ok, mcp_servers} <- ClaudeCode.Utils.Plugins.Mcp.load_plugin_mcp_servers(plugins),
         {:ok, lsp_servers} <- ClaudeCode.Utils.Plugins.Lsp.load_plugin_lsp_servers(plugins) do
      plugin_state = %{
        plugins: plugins,
        agents: agents,
        commands: commands,
        hooks: hooks,
        mcp_servers: mcp_servers,
        lsp_servers: lsp_servers,
        installation_status: nil,
        needs_refresh: false
      }

      # Surface flagged plugin notifications
      flagged = ClaudeCode.Utils.Plugins.Flagging.get_flagged_plugins(plugins)

      Enum.each(flagged, fn flagged_plugin ->
        ClaudeCode.Hooks.NotificationHooks.add_notification(session_id, %{
          key: "flagged-plugin-#{flagged_plugin.id}",
          text: "Plugin #{flagged_plugin.name} has been flagged: #{flagged_plugin.reason}",
          color: "warning",
          priority: :high,
          timeout_ms: nil
        })
      end)

      {:ok, plugin_state}
    end
  end

  @doc """
  Refreshes plugins after a /reload-plugins command.
  This is the Layer-3 swap: commands, agents, hooks, MCP are all reloaded.

  Replaces: refreshActivePlugins() triggered by /reload-plugins
  """
  @spec refresh_plugins(session_id :: String.t(), cwd :: String.t()) ::
          {:ok, map()} | {:error, term()}
  def refresh_plugins(session_id, _cwd) do
    Logger.info("Reloading plugins", session_id: session_id)
    load_all_plugins(session_id)
  end

  # ---------------------------------------------------------------------------
  # useSkillsChange — skill file watcher + command refresh
  # ---------------------------------------------------------------------------

  @doc """
  Refreshes the commands list after a skill file change.
  Clears memoization caches then re-scans from disk.

  Returns `{:ok, [command()]}`.

  Replaces: handleChange in useSkillsChange.ts
  """
  @spec refresh_commands_on_skill_change(cwd :: String.t()) ::
          {:ok, [map()]} | {:error, term()}
  def refresh_commands_on_skill_change(cwd) do
    ClaudeCode.Commands.clear_cache()

    case ClaudeCode.Commands.get_commands(cwd) do
      {:ok, commands} -> {:ok, commands}
      {:error, reason} -> {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # useTurnDiffs — turn-level diff summaries
  # ---------------------------------------------------------------------------

  @type turn_file_diff :: %{
          file_path: String.t(),
          hunks: [map()],
          is_new_file: boolean(),
          lines_added: non_neg_integer(),
          lines_removed: non_neg_integer()
        }

  @type turn_diff :: %{
          turn_index: non_neg_integer(),
          user_prompt_preview: String.t(),
          timestamp: String.t(),
          files: %{String.t() => turn_file_diff()},
          stats: %{
            files_changed: non_neg_integer(),
            lines_added: non_neg_integer(),
            lines_removed: non_neg_integer()
          }
        }

  @doc """
  Computes turn-level file diffs from the message list.

  Only processes messages after `last_processed_index` to avoid O(n) rescans.

  Returns `{completed_turns, current_turn | nil, new_last_index}`.

  Replaces: useTurnDiffs.ts
  """
  @spec compute_turn_diffs(
          messages :: [map()],
          last_processed_index :: non_neg_integer(),
          completed_turns :: [turn_diff()],
          current_turn :: turn_diff() | nil,
          last_turn_index :: non_neg_integer()
        ) ::
          {[turn_diff()], turn_diff() | nil, non_neg_integer()}
  def compute_turn_diffs(messages, last_idx, completed, current, last_turn_idx) do
    new_messages = Enum.drop(messages, last_idx)

    if new_messages == [] do
      {completed, current, last_idx}
    else
      Enum.reduce(new_messages, {completed, current, last_idx, last_turn_idx}, fn
        %{type: "user"} = msg, {compl, cur, idx, turn_idx} ->
          # Start new turn, complete current if exists
          new_completed = if cur, do: compl ++ [cur], else: compl
          new_turn_idx = turn_idx + 1

          new_cur = %{
            turn_index: new_turn_idx,
            user_prompt_preview: truncate_preview(get_user_text(msg)),
            timestamp: Map.get(msg, :timestamp, DateTime.utc_now() |> DateTime.to_iso8601()),
            files: %{},
            stats: %{files_changed: 0, lines_added: 0, lines_removed: 0}
          }

          {new_completed, new_cur, idx + 1, new_turn_idx}

        %{type: "tool_result", tool_name: tool_name} = msg, {compl, cur, idx, turn_idx}
        when tool_name in ["Write", "Edit", "NotebookEdit", "MultiEdit"] ->
          updated_cur = add_file_diff_to_turn(cur, msg)
          {compl, updated_cur, idx + 1, turn_idx}

        _msg, {compl, cur, idx, turn_idx} ->
          {compl, cur, idx + 1, turn_idx}
      end)
      |> then(fn {compl, cur, new_idx, _} -> {compl, cur, new_idx} end)
    end
  end

  defp truncate_preview(text) do
    if String.length(text) > 60, do: String.slice(text, 0, 57) <> "...", else: text
  end

  defp get_user_text(%{content: content}) when is_list(content) do
    content
    |> Enum.filter(&(&1[:type] == "text"))
    |> Enum.map_join(" ", & &1[:text])
  end

  defp get_user_text(%{content: text}) when is_binary(text), do: text
  defp get_user_text(_), do: ""

  defp add_file_diff_to_turn(nil, _msg), do: nil

  defp add_file_diff_to_turn(turn, %{output: output}) do
    case extract_file_diff(output) do
      nil ->
        turn

      {file_path, diff} ->
        updated_files = Map.update(turn.files, file_path, diff, fn existing ->
          merge_file_diffs(existing, diff)
        end)

        lines_added = Map.values(updated_files) |> Enum.sum(& &1.lines_added)
        lines_removed = Map.values(updated_files) |> Enum.sum(& &1.lines_removed)

        %{
          turn
          | files: updated_files,
            stats: %{
              files_changed: map_size(updated_files),
              lines_added: lines_added,
              lines_removed: lines_removed
            }
        }
    end
  end

  defp extract_file_diff(%{file_path: path, hunks: hunks, is_new_file: is_new}) do
    lines_added = Enum.sum(Enum.map(hunks, fn h -> length(h[:added] || []) end))
    lines_removed = Enum.sum(Enum.map(hunks, fn h -> length(h[:removed] || []) end))

    {path,
     %{
       file_path: path,
       hunks: hunks,
       is_new_file: is_new,
       lines_added: lines_added,
       lines_removed: lines_removed
     }}
  end

  defp extract_file_diff(_), do: nil

  defp merge_file_diffs(a, b) do
    %{
      a
      | hunks: a.hunks ++ b.hunks,
        lines_added: a.lines_added + b.lines_added,
        lines_removed: a.lines_removed + b.lines_removed
    }
  end

  # ---------------------------------------------------------------------------
  # fileSuggestions — file-index autocomplete
  # ---------------------------------------------------------------------------

  @doc """
  Generates file path suggestions for the given partial input using the
  background file index.

  Replaces: generateFileSuggestions() from fileSuggestions.ts
  """
  @spec generate_file_suggestions(
          partial :: String.t(),
          cwd :: String.t(),
          opts :: keyword()
        ) :: [map()]
  def generate_file_suggestions(partial, cwd, opts \\ []) do
    ClaudeCode.Services.FileIndex.search(partial, cwd, opts)
  end

  # ---------------------------------------------------------------------------
  # unifiedSuggestions — fused suggestion source
  # ---------------------------------------------------------------------------

  @doc """
  Generates unified suggestions combining file paths, MCP resources, and agents.

  Replaces: generateUnifiedSuggestions() from unifiedSuggestions.ts
  """
  @spec generate_unified_suggestions(
          query :: String.t(),
          opts :: map()
        ) :: [map()]
  def generate_unified_suggestions(query, opts \\ %{}) do
    cwd = Map.get(opts, :cwd, ".")
    mcp_resources = Map.get(opts, :mcp_resources, [])
    agents = Map.get(opts, :agents, [])
    theme = Map.get(opts, :theme, %{})

    file_suggestions =
      if String.starts_with?(query, ["@", "./", "/"]) do
        generate_file_suggestions(query, cwd)
      else
        []
      end

    mcp_suggestions =
      Enum.map(mcp_resources, fn resource ->
        %{
          type: "mcp_resource",
          display_text: resource.name,
          description: resource.description,
          server: resource.server,
          uri: resource.uri
        }
      end)

    agent_suggestions =
      Enum.map(agents, fn agent ->
        color = Map.get(ClaudeCode.AgentColorManager.get_agent_color(agent), :color)

        %{
          type: "agent",
          display_text: agent.name,
          description: agent.description,
          agent_type: agent.type,
          color: color
        }
      end)

    (file_suggestions ++ mcp_suggestions ++ agent_suggestions)
    |> fuzzy_rank(query)
    |> Enum.take(50)
  end

  defp fuzzy_rank(suggestions, ""), do: suggestions

  defp fuzzy_rank(suggestions, query) do
    Enum.sort_by(suggestions, fn s ->
      text = s[:display_text] || s[:file_path] || ""
      -score_match(text, query)
    end)
  end

  defp score_match(text, query) do
    lower_text = String.downcase(text)
    lower_query = String.downcase(query)

    cond do
      lower_text == lower_query -> 100
      String.starts_with?(lower_text, lower_query) -> 80
      String.contains?(lower_text, lower_query) -> 60
      true -> 0
    end
  end
end
