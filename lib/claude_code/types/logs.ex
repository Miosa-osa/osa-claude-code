defmodule ClaudeCode.Types.Logs do
  @moduledoc """
  Log entry and session transcript type definitions.

  Ported from src/types/logs.ts.

  This module is types-only: it contains `@type` declarations for every
  message/entry variant in the TypeScript source, plus the `sort_logs/1`
  helper.
  """

  # ---------------------------------------------------------------------------
  # Serialized message
  # ---------------------------------------------------------------------------

  @typedoc """
  A conversation message as stored in a session log file.

  Extends the base `Message` type with session-level metadata.
  """
  @type serialized_message :: %{
          cwd: String.t(),
          user_type: String.t(),
          entrypoint: String.t() | nil,
          session_id: String.t(),
          timestamp: String.t(),
          version: String.t(),
          git_branch: String.t() | nil,
          slug: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Log option (session list entry)
  # ---------------------------------------------------------------------------

  @typedoc """
  Metadata for a session log as shown in the session picker (`/resume`).
  """
  @type log_option :: %{
          date: String.t(),
          messages: [serialized_message()],
          full_path: String.t() | nil,
          value: integer(),
          created: DateTime.t(),
          modified: DateTime.t(),
          first_prompt: String.t(),
          message_count: non_neg_integer(),
          file_size: non_neg_integer() | nil,
          is_sidechain: boolean(),
          is_lite: boolean() | nil,
          session_id: String.t() | nil,
          team_name: String.t() | nil,
          agent_name: String.t() | nil,
          agent_color: String.t() | nil,
          agent_setting: String.t() | nil,
          is_teammate: boolean() | nil,
          leaf_uuid: String.t() | nil,
          summary: String.t() | nil,
          custom_title: String.t() | nil,
          tag: String.t() | nil,
          file_history_snapshots: [map()] | nil,
          attribution_snapshots: [attribution_snapshot_message()] | nil,
          context_collapse_commits: [context_collapse_commit_entry()] | nil,
          context_collapse_snapshot: context_collapse_snapshot_entry() | nil,
          git_branch: String.t() | nil,
          project_path: String.t() | nil,
          pr_number: integer() | nil,
          pr_url: String.t() | nil,
          pr_repository: String.t() | nil,
          mode: :coordinator | :normal | nil,
          worktree_session: persisted_worktree_session() | nil,
          content_replacements: [map()] | nil
        }

  # ---------------------------------------------------------------------------
  # Named message types (transcript log entries)
  # ---------------------------------------------------------------------------

  @typedoc "An AI-generated summary of the conversation up to a point."
  @type summary_message :: %{
          type: :summary,
          leaf_uuid: String.t(),
          summary: String.t()
        }

  @typedoc "A user-set custom session title."
  @type custom_title_message :: %{
          type: :custom_title,
          session_id: String.t(),
          custom_title: String.t()
        }

  @typedoc """
  An AI-generated session title.

  Distinct from `custom_title_message` so that:
  - User renames always win over AI titles.
  - `reAppendSessionMetadata` never re-appends AI titles.
  - VS Code's CAS check only matches user titles.
  """
  @type ai_title_message :: %{
          type: :ai_title,
          session_id: String.t(),
          ai_title: String.t()
        }

  @typedoc "Records the last user prompt in the session."
  @type last_prompt_message :: %{
          type: :last_prompt,
          session_id: String.t(),
          last_prompt: String.t()
        }

  @typedoc """
  Periodic fork-generated summary of what the agent is currently doing.

  Written every min(5 steps, 2 min) by forking the main thread mid-turn.
  """
  @type task_summary_message :: %{
          type: :task_summary,
          session_id: String.t(),
          summary: String.t(),
          timestamp: String.t()
        }

  @typedoc "A searchable tag attached to a session."
  @type tag_message :: %{
          type: :tag,
          session_id: String.t(),
          tag: String.t()
        }

  @typedoc "Agent name attached to a session."
  @type agent_name_message :: %{
          type: :agent_name,
          session_id: String.t(),
          agent_name: String.t()
        }

  @typedoc "Agent colour attached to a session."
  @type agent_color_message :: %{
          type: :agent_color,
          session_id: String.t(),
          agent_color: String.t()
        }

  @typedoc "Agent definition setting attached to a session."
  @type agent_setting_message :: %{
          type: :agent_setting,
          session_id: String.t(),
          agent_setting: String.t()
        }

  @typedoc """
  Links a session to a GitHub pull request.
  """
  @type pr_link_message :: %{
          type: :pr_link,
          session_id: String.t(),
          pr_number: integer(),
          pr_url: String.t(),
          pr_repository: String.t(),
          timestamp: String.t()
        }

  @typedoc "Session mode entry (coordinator vs normal)."
  @type mode_entry :: %{
          type: :mode,
          session_id: String.t(),
          mode: :coordinator | :normal
        }

  # ---------------------------------------------------------------------------
  # Worktree session
  # ---------------------------------------------------------------------------

  @typedoc """
  Persisted worktree session state for resume.

  Subset of `WorktreeSession` — excludes ephemeral fields only needed for
  first-run analytics.
  """
  @type persisted_worktree_session :: %{
          original_cwd: String.t(),
          worktree_path: String.t(),
          worktree_name: String.t(),
          worktree_branch: String.t() | nil,
          original_branch: String.t() | nil,
          original_head_commit: String.t() | nil,
          session_id: String.t(),
          tmux_session_name: String.t() | nil,
          hook_based: boolean() | nil
        }

  @typedoc """
  Records whether the session is currently inside a worktree.

  Last-wins: enter writes the session, exit writes `nil`.
  """
  @type worktree_state_entry :: %{
          type: :worktree_state,
          session_id: String.t(),
          worktree_session: persisted_worktree_session() | nil
        }

  # ---------------------------------------------------------------------------
  # Content replacement
  # ---------------------------------------------------------------------------

  @typedoc """
  Records content blocks whose in-context representation was replaced with
  a smaller stub. Replayed on resume for prompt-cache stability.
  """
  @type content_replacement_entry :: %{
          type: :content_replacement,
          session_id: String.t(),
          agent_id: String.t() | nil,
          replacements: [map()]
        }

  # ---------------------------------------------------------------------------
  # File history
  # ---------------------------------------------------------------------------

  @typedoc "A file-history snapshot stored in the transcript."
  @type file_history_snapshot_message :: %{
          type: :file_history_snapshot,
          message_id: String.t(),
          snapshot: map(),
          is_snapshot_update: boolean()
        }

  # ---------------------------------------------------------------------------
  # Attribution
  # ---------------------------------------------------------------------------

  @typedoc "Per-file attribution state tracking Claude's character contributions."
  @type file_attribution_state :: %{
          content_hash: String.t(),
          claude_contribution: non_neg_integer(),
          mtime: integer()
        }

  @typedoc """
  Attribution snapshot stored in the session transcript.

  Tracks character-level contributions by Claude for commit attribution.
  """
  @type attribution_snapshot_message :: %{
          type: :attribution_snapshot,
          message_id: String.t(),
          surface: String.t(),
          file_states: %{String.t() => file_attribution_state()},
          prompt_count: non_neg_integer() | nil,
          prompt_count_at_last_commit: non_neg_integer() | nil,
          permission_prompt_count: non_neg_integer() | nil,
          permission_prompt_count_at_last_commit: non_neg_integer() | nil,
          escape_count: non_neg_integer() | nil,
          escape_count_at_last_commit: non_neg_integer() | nil
        }

  # ---------------------------------------------------------------------------
  # Transcript message
  # ---------------------------------------------------------------------------

  @typedoc """
  A full transcript message as stored in the JSONL log file.
  """
  @type transcript_message :: %{
          parent_uuid: String.t() | nil,
          logical_parent_uuid: String.t() | nil,
          is_sidechain: boolean(),
          git_branch: String.t() | nil,
          agent_id: String.t() | nil,
          team_name: String.t() | nil,
          agent_name: String.t() | nil,
          agent_color: String.t() | nil,
          prompt_id: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Speculation accept
  # ---------------------------------------------------------------------------

  @typedoc "Records when a speculative turn was accepted and how much time it saved."
  @type speculation_accept_message :: %{
          type: :speculation_accept,
          timestamp: String.t(),
          time_saved_ms: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Context collapse (obfuscated entry types)
  # ---------------------------------------------------------------------------

  @typedoc """
  A persisted context-collapse commit.

  Stores enough information to reconstruct the splice instruction on resume.
  The archived messages themselves are NOT persisted — they're already in the
  transcript as ordinary messages. The `type` key is intentionally obfuscated
  (`marble-origami-commit`) to match the gate name and avoid leaking feature
  names into external builds.
  """
  @type context_collapse_commit_entry :: %{
          type: :"marble-origami-commit",
          session_id: String.t(),
          collapse_id: String.t(),
          summary_uuid: String.t(),
          summary_content: String.t(),
          summary: String.t(),
          first_archived_uuid: String.t(),
          last_archived_uuid: String.t()
        }

  @typedoc """
  Snapshot of the staged queue and spawn-trigger state.

  Last-wins — only the most recent snapshot entry is applied on restore.
  """
  @type context_collapse_snapshot_entry :: %{
          type: :"marble-origami-snapshot",
          session_id: String.t(),
          staged: [
            %{
              start_uuid: String.t(),
              end_uuid: String.t(),
              summary: String.t(),
              risk: number(),
              staged_at: integer()
            }
          ],
          armed: boolean(),
          last_spawn_tokens: integer()
        }

  # ---------------------------------------------------------------------------
  # Entry discriminated union
  # ---------------------------------------------------------------------------

  @typedoc """
  Any entry that can appear in a session transcript JSONL file.
  """
  @type entry ::
          transcript_message()
          | summary_message()
          | custom_title_message()
          | ai_title_message()
          | last_prompt_message()
          | task_summary_message()
          | tag_message()
          | agent_name_message()
          | agent_color_message()
          | agent_setting_message()
          | pr_link_message()
          | file_history_snapshot_message()
          | attribution_snapshot_message()
          | speculation_accept_message()
          | mode_entry()
          | worktree_state_entry()
          | content_replacement_entry()
          | context_collapse_commit_entry()
          | context_collapse_snapshot_entry()

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  @doc """
  Sorts a list of `log_option()` maps newest-modified first.

  When two entries have equal `:modified` timestamps, the one with the later
  `:created` timestamp sorts first.
  """
  @spec sort_logs([log_option()]) :: [log_option()]
  def sort_logs(logs) when is_list(logs) do
    Enum.sort(logs, fn a, b ->
      modified_diff = DateTime.compare(b.modified, a.modified)

      case modified_diff do
        :eq -> DateTime.compare(b.created, a.created) != :lt
        :gt -> true
        :lt -> false
      end
    end)
  end
end
