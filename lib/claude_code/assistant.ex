defmodule ClaudeCode.Assistant do
  @moduledoc """
  KAIROS assistant mode — persistent conversational assistant with session history.

  The assistant mode provides a persistent, multi-turn conversational experience
  by loading prior session history from the CCR events API before each turn,
  rendering it into the REPL, and connecting to the active session via WebSocket.

  ## Session history

  Session history is paginated via the `/v1/sessions/{id}/events` API. The
  assistant loads the most recent page (`anchor_to_latest=true`) and then
  optionally loads older pages on demand as the user scrolls up.

  Each `HistoryPage` contains:
  - `events` — list of `SDKMessage` maps in chronological order
  - `first_id` — cursor for fetching the next-older page
  - `has_more` — whether older pages exist

  ## Viewer-only mode

  When `viewer_only: true`, the assistant connects to an existing remote session
  but does NOT send interrupt signals on Ctrl+C / Escape. Used when a user
  opens the assistant tab while an agent session is actively running — they
  want to observe without interfering.

  ## History auth context

  A `HistoryAuthCtx` is created once per session (one API call to get the
  OAuth token + org UUID) and reused for all page fetches. This avoids
  repeated auth overhead during back-scroll.
  """

  require Logger

  alias ClaudeCode.Remote.{MessageAdapter, SessionManager}

  @history_page_size 100

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type history_page :: %{
          events: list(map()),
          first_id: String.t() | nil,
          has_more: boolean()
        }

  @type history_auth_ctx :: %{
          base_url: String.t(),
          headers: map()
        }

  @type assistant_config :: %{
          required(:session_id) => String.t(),
          required(:get_access_token) => (-> String.t()),
          required(:org_uuid) => String.t(),
          optional(:viewer_only) => boolean(),
          optional(:has_initial_prompt) => boolean()
        }

  # ---------------------------------------------------------------------------
  # Public API — history
  # ---------------------------------------------------------------------------

  @doc """
  Build the auth context for history API calls.

  This is an HTTP call to get fresh credentials; call it once and reuse
  the returned struct for all subsequent `fetch_*` calls.
  """
  @spec create_history_auth_ctx(String.t(), String.t(), String.t()) ::
          {:ok, history_auth_ctx()} | {:error, term()}
  def create_history_auth_ctx(session_id, access_token, org_uuid) do
    base_url = Application.get_env(:claude_code, :api_base_url, "https://api.anthropic.com")
    events_url = "#{base_url}/v1/sessions/#{session_id}/events"

    ctx = %{
      base_url: events_url,
      headers: %{
        "Authorization" => "Bearer #{access_token}",
        "Content-Type" => "application/json",
        "anthropic-version" => "2023-06-01",
        "anthropic-beta" => "ccr-byoc-2025-07-29",
        "x-organization-uuid" => org_uuid
      }
    }

    {:ok, ctx}
  end

  @doc """
  Fetch the most recent page of session events (newest `limit` events,
  chronological order).

  Returns `{:ok, history_page}` or `nil` on error.
  """
  @spec fetch_latest_events(history_auth_ctx(), pos_integer()) ::
          {:ok, history_page()} | {:error, term()}
  def fetch_latest_events(ctx, limit \\ @history_page_size) do
    fetch_page(ctx, %{limit: limit, anchor_to_latest: true}, "fetchLatestEvents")
  end

  @doc """
  Fetch events older than `before_id` (for back-scroll pagination).
  """
  @spec fetch_older_events(history_auth_ctx(), String.t(), pos_integer()) ::
          {:ok, history_page()} | {:error, term()}
  def fetch_older_events(ctx, before_id, limit \\ @history_page_size) do
    fetch_page(ctx, %{limit: limit, before_id: before_id}, "fetchOlderEvents")
  end

  # ---------------------------------------------------------------------------
  # Public API — session management
  # ---------------------------------------------------------------------------

  @doc """
  Start an assistant session: load history, connect to the WebSocket, and
  return a `SessionManager` pid for the caller to interact with.

  The `callbacks` map is forwarded to `SessionManager.start_link/3`.
  """
  @spec start_session(assistant_config(), map()) ::
          {:ok, %{manager: pid(), history: list(map())}} | {:error, term()}
  def start_session(config, callbacks) do
    access_token = config.get_access_token.()
    session_id = config.session_id
    org_uuid = config.org_uuid

    # Load initial history
    history =
      case create_history_auth_ctx(session_id, access_token, org_uuid) do
        {:ok, ctx} ->
          case fetch_latest_events(ctx) do
            {:ok, page} ->
              convert_history_events(page.events)

            {:error, reason} ->
              Logger.warning("[assistant] Failed to load history: #{inspect(reason)}")
              []
          end

        {:error, reason} ->
          Logger.warning("[assistant] Failed to build history auth: #{inspect(reason)}")
          []
      end

    # Build remote session config
    session_config = %{
      session_id: session_id,
      get_access_token: config.get_access_token,
      org_uuid: org_uuid,
      viewer_only: Map.get(config, :viewer_only, false),
      has_initial_prompt: Map.get(config, :has_initial_prompt, false)
    }

    case SessionManager.start_link(session_config, callbacks) do
      {:ok, manager} ->
        {:ok, %{manager: manager, history: history}}

      {:error, reason} ->
        {:error, {:session_manager_failed, reason}}
    end
  end

  @doc """
  Send a user message to the assistant session.
  """
  @spec send_message(pid(), map()) :: {:ok, boolean()}
  def send_message(manager, content) do
    SessionManager.send_message(manager, content)
  end

  @doc """
  Interrupt the current request (only when not viewer_only).
  """
  @spec interrupt(pid()) :: :ok
  def interrupt(manager) do
    SessionManager.interrupt(manager)
  end

  @doc """
  Disconnect the assistant session.
  """
  @spec disconnect(pid()) :: :ok
  def disconnect(manager) do
    SessionManager.disconnect(manager)
  end

  @doc """
  Reconnect the WebSocket (e.g. after container restart).
  """
  @spec reconnect(pid()) :: :ok
  def reconnect(manager) do
    SessionManager.reconnect(manager)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp fetch_page(ctx, params, label) do
    headers =
      ctx.headers
      |> Enum.map(fn {k, v} -> {k, v} end)

    query = URI.encode_query(params)
    url = "#{ctx.base_url}?#{query}"

    case Req.get(url, headers: headers, receive_timeout: 15_000) do
      {:ok, %{status: 200, body: body}} ->
        events = List.wrap(body["data"])
        has_more = body["has_more"] || false
        first_id = body["first_id"]

        {:ok,
         %{
           events: events,
           first_id: first_id,
           has_more: has_more
         }}

      {:ok, %{status: status}} ->
        Logger.debug("[assistant] #{label}: HTTP #{status}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        Logger.debug("[assistant] #{label}: request failed: #{inspect(reason)}")
        {:error, {:request_failed, reason}}
    end
  end

  # Convert raw SDK event maps to internal message format using the message adapter.
  # History events use both convert_tool_results and convert_user_text_messages
  # since we need to render the full conversation history.
  defp convert_history_events(events) do
    opts = %{convert_tool_results: true, convert_user_text_messages: true}

    events
    |> Enum.flat_map(fn event ->
      case MessageAdapter.convert(event, opts) do
        {:message, msg} -> [msg]
        {:stream_event, _} -> []
        :ignored -> []
      end
    end)
  end
end
