defmodule ClaudeCode.Hooks.MiscHooks do
  @moduledoc """
  Miscellaneous and utility hooks that don't fit a larger domain grouping.

  Ports the following TypeScript hooks:
  - useFileHistorySnapshotInit.ts — restores file history state from log on mount
  - useLogMessages.ts — transcript logging (core logic in AgentHooks; this tracks compaction)
  - useIdeAtMentioned.ts — see IdeHooks
  - useUpdateNotification.ts — version update banner (core logic in UiHooks)
  - useDiffInIDE.ts — opens a file diff in the IDE via MCP call
  - useSkillImprovementSurvey.ts — see SkillHooks
  - useClaudeCodeHintRecommendation.tsx — claude-code-hint plugin recommendation
  - useLspPluginRecommendation.tsx — LSP plugin recommendation
  - usePluginRecommendationBase.tsx — see NotificationHooks

  Also covers small utility hooks:
  - usePrStatus.ts — see CommandHooks
  - useMinDisplayTime.ts — see UiHooks
  - useTimeout.ts — see UiHooks
  - useCancelRequest.ts — see CommandHooks
  - usePromptSuggestion.ts — see InputHooks

  In Elixir:
  - File history snapshot init is called once from Session.init/1
  - IDE diff opening is a direct MCP RPC call
  - Plugin recommendations use the base state machine in NotificationHooks
  """

  require Logger

  # ---------------------------------------------------------------------------
  # useFileHistorySnapshotInit — restore file history state
  # ---------------------------------------------------------------------------

  @doc """
  Restores file history state from saved snapshot logs on session init.
  Should be called once during session initialization.

  Replaces: useFileHistorySnapshotInit.ts
  """
  @spec init_file_history_snapshot(
          session_id :: String.t(),
          initial_snapshots :: [map()] | nil
        ) :: :ok
  def init_file_history_snapshot(_session_id, nil), do: :ok
  def init_file_history_snapshot(_session_id, []), do: :ok

  def init_file_history_snapshot(session_id, snapshots) do
    if ClaudeCode.Utils.FileHistory.file_history_enabled?() do
      ClaudeCode.Utils.FileHistory.restore_state_from_log(session_id, snapshots)
    else
      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # useDiffInIDE — open diffs in IDE
  # ---------------------------------------------------------------------------

  @doc """
  Opens a file diff in the IDE via MCP RPC call.
  Silently no-ops if no IDE client is connected.

  Replaces: useDiffInIDE.ts
  """
  @spec open_diff_in_ide(
          ide_client :: map() | nil,
          file_path :: String.t(),
          original_content :: String.t(),
          modified_content :: String.t()
        ) :: :ok | {:error, term()}
  def open_diff_in_ide(nil, _file_path, _original, _modified), do: :ok

  def open_diff_in_ide(ide_client, file_path, original_content, modified_content) do
    case ClaudeCode.MCP.Client.call_tool(
           ide_client.pid,
           "openDiff",
           %{
             filePath: file_path,
             originalContent: original_content,
             modifiedContent: modified_content
           }
         ) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Logger.debug("Failed to open diff in IDE", reason: reason, file: file_path)
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # useClaudeCodeHintRecommendation — claude-code-hint plugin recommendation
  # ---------------------------------------------------------------------------

  @claude_code_hint_plugin_id "claude-code-hint"

  @doc """
  Checks if the claude-code-hint plugin should be recommended to the user.

  Gates (all must pass):
  1. Not in remote mode
  2. No recommendation already showing
  3. Plugin not already installed
  4. User hasn't disabled recommendations

  Returns `{:ok, recommendation}` or `{:skip, reason}`.

  Replaces: useClaudeCodeHintRecommendation.tsx
  """
  @spec check_claude_code_hint_recommendation(
          state :: map(),
          installed_plugins :: [map()]
        ) :: {:ok, map()} | {:skip, atom()}
  def check_claude_code_hint_recommendation(state, installed_plugins) do
    already_installed = Enum.any?(installed_plugins, &(&1.id == @claude_code_hint_plugin_id))

    ClaudeCode.Hooks.NotificationHooks.try_resolve_recommendation(state, fn ->
      if already_installed do
        nil
      else
        case ClaudeCode.Utils.Plugins.MarketplaceManager.get_plugin_by_id(@claude_code_hint_plugin_id) do
          {:ok, plugin_data} ->
            %{
              plugin_id: @claude_code_hint_plugin_id,
              plugin_name: plugin_data.name,
              plugin_description: plugin_data.description
            }

          _ ->
            nil
        end
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # useLspPluginRecommendation — LSP plugin recommendation on file edit
  # ---------------------------------------------------------------------------

  @doc """
  Checks if an LSP plugin should be recommended based on the file extension
  of the most recently edited file.

  Gates:
  1. Not in remote mode
  2. No recommendation already showing (one per session)
  3. File extension has a matching LSP plugin
  4. The LSP binary is installed on the system
  5. The plugin is not already installed
  6. User hasn't said "never suggest" for this plugin

  Returns `{:ok, recommendation}` or `{:skip, reason}`.

  Replaces: useLspPluginRecommendation.tsx
  """
  @spec check_lsp_plugin_recommendation(
          state :: map(),
          file_path :: String.t(),
          installed_plugins :: [map()]
        ) :: {:ok, map()} | {:skip, atom()}
  def check_lsp_plugin_recommendation(state, file_path, installed_plugins) do
    extension = Path.extname(file_path)

    ClaudeCode.Hooks.NotificationHooks.try_resolve_recommendation(state, fn ->
      case ClaudeCode.Utils.Plugins.LspRecommendation.get_matching_lsp_plugins(extension) do
        [] ->
          nil

        [plugin | _rest] ->
          already_installed = Enum.any?(installed_plugins, &(&1.id == plugin.id))
          binary_available = ClaudeCode.Utils.System.binary_available?(plugin.lsp_binary)

          if already_installed or not binary_available do
            nil
          else
            %{
              plugin_id: plugin.id,
              plugin_name: plugin.name,
              plugin_description: plugin.description,
              file_extension: extension,
              shown_at: System.monotonic_time(:millisecond)
            }
          end
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # useClipboardImageHint — clipboard image presence hint
  # ---------------------------------------------------------------------------

  @doc """
  Returns a clipboard image hint notification if the clipboard contains an image.

  Replaces: useClipboardImageHint.ts (notification generation)
  """
  @spec build_clipboard_image_hint_notification() :: map() | nil
  def build_clipboard_image_hint_notification do
    if ClaudeCode.Hooks.InputHooks.clipboard_has_image?() do
      %{
        key: "clipboard-image-hint",
        text: "Clipboard contains an image — press Ctrl+V to paste",
        color: "suggestion",
        priority: :low,
        timeout_ms: 5_000
      }
    else
      nil
    end
  end
end
