defmodule ClaudeCode.Server.Types do
  @moduledoc """
  Types for the direct-connect server subsystem.

  Ported from: src/server/types.ts

  Defines the configuration and session state types used by the server module
  when Claude Code operates as a headless API server or direct-connect client.
  """

  # ── Server configuration ───────────────────────────────────────────────────

  @typedoc """
  Configuration for a running server instance.

  * `:port`             – TCP port to listen on
  * `:host`             – hostname / IP to bind
  * `:auth_token`       – Bearer token required from clients
  * `:unix`             – optional Unix socket path (overrides TCP)
  * `:idle_timeout_ms`  – idle timeout for detached sessions in ms; 0 = never
  * `:max_sessions`     – maximum concurrent sessions (nil = unlimited)
  * `:workspace`        – default workspace directory for sessions without cwd
  """
  @type server_config :: %{
          port: non_neg_integer(),
          host: String.t(),
          auth_token: String.t(),
          unix: String.t() | nil,
          idle_timeout_ms: non_neg_integer() | nil,
          max_sessions: pos_integer() | nil,
          workspace: String.t() | nil
        }

  # ── Session state ──────────────────────────────────────────────────────────

  @typedoc "Lifecycle state of a managed session."
  @type session_state :: :starting | :running | :detached | :stopping | :stopped

  @typedoc """
  Runtime information for an active or recently-active session.

  * `:id`          – server-assigned session ID
  * `:status`      – current lifecycle state
  * `:created_at`  – Unix timestamp (ms) when the session was created
  * `:work_dir`    – working directory for this session
  * `:os_pid`      – OS process ID (nil if the process has not started or has exited)
  * `:session_key` – optional stable session key for resumption
  """
  @type session_info :: %{
          id: String.t(),
          status: session_state(),
          created_at: non_neg_integer(),
          work_dir: String.t(),
          os_pid: non_neg_integer() | nil,
          session_key: String.t() | nil
        }

  # ── Session index ──────────────────────────────────────────────────────────

  @typedoc """
  Persisted metadata for a single session, stored in `~/.claude/server-sessions.json`.

  * `:session_id`            – server-assigned session ID
  * `:transcript_session_id` – the Claude transcript session ID used for `--resume`
  * `:cwd`                   – working directory
  * `:permission_mode`       – optional permission mode string
  * `:created_at`            – Unix timestamp (ms) of creation
  * `:last_active_at`        – Unix timestamp (ms) of last activity
  """
  @type session_index_entry :: %{
          session_id: String.t(),
          transcript_session_id: String.t(),
          cwd: String.t(),
          permission_mode: String.t() | nil,
          created_at: non_neg_integer(),
          last_active_at: non_neg_integer()
        }

  @typedoc "Map from stable session key to session metadata."
  @type session_index :: %{String.t() => session_index_entry()}

  # ── Connect response ───────────────────────────────────────────────────────

  @typedoc """
  Parsed connect response from `POST /sessions`.

  * `:session_id` – server-assigned session identifier
  * `:ws_url`     – WebSocket URL for the session
  * `:work_dir`   – optional working directory assigned by the server
  """
  @type connect_response :: %{
          session_id: String.t(),
          ws_url: String.t(),
          work_dir: String.t() | nil
        }

  # ── Helpers ────────────────────────────────────────────────────────────────

  @doc "Parse a raw JSON map into a `connect_response`, returning `{:ok, map}` or `{:error, reason}`."
  @spec parse_connect_response(map()) :: {:ok, connect_response()} | {:error, String.t()}
  def parse_connect_response(raw) when is_map(raw) do
    with session_id when is_binary(session_id) <- Map.get(raw, "session_id"),
         ws_url when is_binary(ws_url) <- Map.get(raw, "ws_url") do
      {:ok,
       %{
         session_id: session_id,
         ws_url: ws_url,
         work_dir: Map.get(raw, "work_dir")
       }}
    else
      _ -> {:error, "Invalid connect response: missing session_id or ws_url"}
    end
  end

  def parse_connect_response(_), do: {:error, "Connect response is not an object"}
end
