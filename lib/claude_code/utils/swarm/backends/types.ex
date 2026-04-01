defmodule ClaudeCode.Utils.Swarm.Backends.Types do
  @moduledoc """
  Type definitions for swarm teammate execution backends.

  Ported from: src/utils/swarm/backends/types.ts

  ## Backend types

  - `:tmux` — Uses tmux for pane management (works in tmux or standalone).
  - `:iterm2` — Uses iTerm2 native split panes via the `it2` CLI.
  - `:in_process` — Runs the teammate in the same BEAM node with isolated context.

  ## Interface contracts

  Two distinct behaviours are defined here as documentation:

  `PaneBackend` — low-level pane operations (create, style, kill, hide/show).
  `TeammateExecutor` — high-level teammate lifecycle (spawn, send, terminate, kill).
  """

  # ── Backend type atoms ──────────────────────────────────────────────────

  @type backend_type :: :tmux | :iterm2 | :in_process
  @type pane_backend_type :: :tmux | :iterm2
  @type pane_id :: String.t()

  # ── Pane result ─────────────────────────────────────────────────────────

  @type create_pane_result :: %{
          pane_id: pane_id(),
          is_first_teammate: boolean()
        }

  # ── Teammate identity ────────────────────────────────────────────────────

  @type teammate_identity :: %{
          required(:name) => String.t(),
          required(:team_name) => String.t(),
          optional(:color) => String.t() | nil,
          optional(:plan_mode_required) => boolean()
        }

  # ── Teammate spawn config ────────────────────────────────────────────────

  @type teammate_spawn_config :: %{
          required(:name) => String.t(),
          required(:team_name) => String.t(),
          required(:prompt) => String.t(),
          required(:cwd) => String.t(),
          required(:parent_session_id) => String.t(),
          optional(:model) => String.t() | nil,
          optional(:color) => String.t() | nil,
          optional(:plan_mode_required) => boolean(),
          optional(:system_prompt) => String.t() | nil,
          optional(:system_prompt_mode) => :default | :replace | :append,
          optional(:worktree_path) => String.t() | nil,
          optional(:permissions) => [String.t()],
          optional(:allow_permission_prompts) => boolean()
        }

  # ── Teammate spawn result ────────────────────────────────────────────────

  @type teammate_spawn_result :: %{
          required(:success) => boolean(),
          required(:agent_id) => String.t(),
          optional(:error) => String.t() | nil,
          optional(:task_id) => String.t() | nil,
          optional(:pane_id) => pane_id() | nil
        }

  # ── Teammate message ─────────────────────────────────────────────────────

  @type teammate_message :: %{
          required(:text) => String.t(),
          required(:from) => String.t(),
          optional(:color) => String.t() | nil,
          optional(:timestamp) => String.t() | nil,
          optional(:summary) => String.t() | nil
        }

  # ── Backend detection result ─────────────────────────────────────────────

  @type backend_detection_result :: %{
          required(:backend) => module(),
          required(:is_native) => boolean(),
          optional(:needs_it2_setup) => boolean()
        }

  # ── Type guards ─────────────────────────────────────────────────────────

  @doc "Return true if the given backend type uses terminal panes."
  @spec is_pane_backend?(backend_type()) :: boolean()
  def is_pane_backend?(:tmux), do: true
  def is_pane_backend?(:iterm2), do: true
  def is_pane_backend?(:in_process), do: false
  def is_pane_backend?(_), do: false
end
