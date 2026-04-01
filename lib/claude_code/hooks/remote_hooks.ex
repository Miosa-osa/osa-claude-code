defmodule ClaudeCode.Hooks.RemoteHooks do
  @moduledoc """
  Remote session, SSH, and bridge communication hooks.

  Ports the following TypeScript hooks:
  - useRemoteSession.ts — WebSocket-based remote session management
  - useSSHSession.ts — SSH-based remote session integration
  - useDirectConnect.ts — direct WebSocket connection to a remote agent instance
  - useReplBridge.tsx — WebSocket bridge to external SDK/remote REPL clients
  - useAssistantHistory.ts — paginated remote session history loading

  In Elixir:
  - Remote sessions are managed by `ClaudeCode.Remote.SessionManager`
  - SSH sessions are managed by `ClaudeCode.SSH.SessionManager`
  - Direct connect uses `ClaudeCode.Remote.DirectConnect` (WebSocket client)
  - REPL bridge is `ClaudeCode.Bridge.ReplBridge` (supervised WebSocket server)
  - History pagination is implemented as a GenServer with page cursor state
  - All message routing goes through PubSub topics per session

  Constants:
  - `@bridge_failure_dismiss_ms` — 10s before auto-clearing replBridgeEnabled
  - `@max_bridge_failures` — 3 consecutive failures before permanent disable
  """

  require Logger

  alias ClaudeCode.State.Store

  @pubsub ClaudeCode.PubSub
  @bridge_failure_dismiss_ms 10_000
  @max_bridge_failures 3

  # ---------------------------------------------------------------------------
  # Remote session types
  # ---------------------------------------------------------------------------

  @type remote_connection_status ::
          :connecting | :connected | :reconnecting | :disconnected

  @type remote_message_content :: map()

  # ---------------------------------------------------------------------------
  # useRemoteSession — WebSocket remote session
  # ---------------------------------------------------------------------------

  @doc """
  Starts a remote session connection for the given session ID.
  Delegates to `ClaudeCode.Remote.SessionManager` which manages the WebSocket.

  Returns `{:ok, manager_pid}` or `{:error, reason}`.

  Replaces: useRemoteSession.ts (WebSocket setup + event routing)
  """
  @spec start_remote_session(
          session_id :: String.t(),
          config :: map()
        ) :: {:ok, pid()} | {:error, term()}
  def start_remote_session(session_id, config) do
    case ClaudeCode.Remote.SessionManager.start(session_id, config) do
      {:ok, pid} ->
        # Subscribe to messages from the remote session
        Phoenix.PubSub.subscribe(
          @pubsub,
          "remote_session:#{session_id}"
        )

        {:ok, pid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Sends a message to the remote session.

  Replaces: sendMessage() from useRemoteSession.ts
  """
  @spec send_remote_message(
          session_id :: String.t(),
          content :: remote_message_content()
        ) :: :ok | {:error, :not_connected}
  def send_remote_message(session_id, content) do
    ClaudeCode.Remote.SessionManager.send_message(session_id, content)
  end

  @doc """
  Cancels the active remote request.

  Replaces: cancelRequest() from useRemoteSession.ts
  """
  @spec cancel_remote_request(session_id :: String.t()) :: :ok
  def cancel_remote_request(session_id) do
    ClaudeCode.Remote.SessionManager.cancel(session_id)
  end

  @doc """
  Disconnects the remote session cleanly.

  Replaces: disconnect() from useRemoteSession.ts
  """
  @spec disconnect_remote_session(session_id :: String.t()) :: :ok
  def disconnect_remote_session(session_id) do
    ClaudeCode.Remote.SessionManager.disconnect(session_id)
  end

  # ---------------------------------------------------------------------------
  # useSSHSession — SSH-based remote session
  # ---------------------------------------------------------------------------

  @doc """
  Configures the SSH session for the REPL. The SSH process is assumed already
  started by startup code; this wires the message routing.

  Replaces: useSSHSession.ts (effect setup)
  """
  @spec configure_ssh_session(
          session_id :: String.t(),
          ssh_session :: map()
        ) :: :ok | {:error, term()}
  def configure_ssh_session(session_id, ssh_session) do
    Phoenix.PubSub.subscribe(@pubsub, "ssh_session:#{session_id}")

    ClaudeCode.SSH.SessionManager.register_message_handler(
      ssh_session.manager_pid,
      fn message ->
        Phoenix.PubSub.broadcast(
          @pubsub,
          "session:#{session_id}",
          {:ssh_message, message}
        )
      end
    )
  end

  @doc """
  Sends a message through the SSH session.

  Replaces: sendMessage() from useSSHSession.ts
  """
  @spec send_ssh_message(
          ssh_session :: map(),
          content :: remote_message_content()
        ) :: {:ok, boolean()} | {:error, term()}
  def send_ssh_message(ssh_session, content) do
    ClaudeCode.SSH.SessionManager.send_message(ssh_session.manager_pid, content)
  end

  # ---------------------------------------------------------------------------
  # useDirectConnect — direct WebSocket agent connection
  # ---------------------------------------------------------------------------

  @doc """
  Starts a direct WebSocket connection to a running agent instance.

  Replaces: useDirectConnect.ts (WebSocket setup + message routing)
  """
  @spec start_direct_connect(
          session_id :: String.t(),
          url :: String.t(),
          opts :: keyword()
        ) :: {:ok, pid()} | {:error, term()}
  def start_direct_connect(session_id, url, opts \\ []) do
    case ClaudeCode.Remote.DirectConnect.start(url, session_id, opts) do
      {:ok, pid} ->
        Phoenix.PubSub.subscribe(@pubsub, "direct_connect:#{session_id}")
        {:ok, pid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # useReplBridge — SDK / remote REPL bridge
  # ---------------------------------------------------------------------------

  @type bridge_state :: %{
          status: :disconnected | :connecting | :connected | :failed,
          failure_count: non_neg_integer(),
          permanently_disabled: boolean()
        }

  @doc """
  Returns initial REPL bridge state.

  Replaces: initial state in useReplBridge.tsx
  """
  @spec initial_bridge_state() :: bridge_state()
  def initial_bridge_state do
    %{
      status: :disconnected,
      failure_count: 0,
      permanently_disabled: false
    }
  end

  @doc """
  Starts the REPL bridge connection.
  Returns `{:ok, new_state}` or `{:error, new_state}` if permanently disabled.

  Replaces: initReplBridge() from useReplBridge.tsx
  """
  @spec start_repl_bridge(
          session_id :: String.t(),
          state :: bridge_state()
        ) :: {:ok, bridge_state()} | {:error, bridge_state()}
  def start_repl_bridge(_session_id, %{permanently_disabled: true} = state) do
    {:error, state}
  end

  def start_repl_bridge(session_id, state) do
    case ClaudeCode.Bridge.ReplBridge.init(session_id) do
      {:ok, _bridge_pid} ->
        new_state = %{state | status: :connected, failure_count: 0}
        {:ok, new_state}

      {:error, reason} ->
        Logger.warning("REPL bridge failed to start", reason: reason, session_id: session_id)
        new_count = state.failure_count + 1

        if new_count >= @max_bridge_failures do
          {:error, %{state | status: :failed, failure_count: new_count, permanently_disabled: true}}
        else
          schedule_bridge_failure_dismiss()
          {:error, %{state | status: :failed, failure_count: new_count}}
        end
    end
  end

  @doc """
  Schedules clearing of the bridge failure state after `@bridge_failure_dismiss_ms`.

  Replaces: BRIDGE_FAILURE_DISMISS_MS timer in useReplBridge.tsx
  """
  @spec schedule_bridge_failure_dismiss() :: reference()
  def schedule_bridge_failure_dismiss do
    Process.send_after(self(), :clear_bridge_failure, @bridge_failure_dismiss_ms)
  end

  # ---------------------------------------------------------------------------
  # useAssistantHistory — paginated session history
  # ---------------------------------------------------------------------------

  @doc """
  Creates an auth context for fetching remote session history.

  Replaces: createHistoryAuthCtx() from useAssistantHistory.ts
  """
  @spec create_history_auth_ctx(config :: map()) :: map() | nil
  def create_history_auth_ctx(%{is_viewer_only: true} = config) do
    ClaudeCode.Remote.SessionHistory.create_auth_ctx(config)
  end

  def create_history_auth_ctx(_config), do: nil

  @doc """
  Fetches the latest (newest) events page for a remote session.

  Replaces: fetchLatestEvents() from useAssistantHistory.ts
  """
  @spec fetch_latest_history_events(
          session_id :: String.t(),
          auth_ctx :: map()
        ) :: {:ok, map()} | {:error, term()}
  def fetch_latest_history_events(session_id, auth_ctx) do
    ClaudeCode.Remote.SessionHistory.fetch_latest_events(session_id, auth_ctx)
  end

  @doc """
  Fetches older (paginated) events for infinite scroll.

  Replaces: fetchOlderEvents() from useAssistantHistory.ts
  """
  @spec fetch_older_history_events(
          session_id :: String.t(),
          auth_ctx :: map(),
          cursor :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def fetch_older_history_events(session_id, auth_ctx, cursor) do
    ClaudeCode.Remote.SessionHistory.fetch_older_events(session_id, auth_ctx, cursor)
  end

  @doc """
  Determines whether older events should be prefetch-loaded as the user
  scrolls near the top. Returns true when within `prefetch_threshold_rows`
  of the viewport top.

  Replaces: PREFETCH_THRESHOLD_ROWS logic from useAssistantHistory.ts
  """
  @spec should_load_older_events?(
          scroll_top :: non_neg_integer(),
          prefetch_threshold_rows :: pos_integer()
        ) :: boolean()
  def should_load_older_events?(scroll_top, prefetch_threshold_rows \\ 40) do
    scroll_top <= prefetch_threshold_rows
  end
end
