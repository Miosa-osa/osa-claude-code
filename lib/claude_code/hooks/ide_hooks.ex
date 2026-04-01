defmodule ClaudeCode.Hooks.IdeHooks do
  @moduledoc """
  IDE integration hooks (MCP-based VS Code / JetBrains / Cursor integration).

  Ports the following TypeScript hooks:
  - useIdeConnectionStatus.ts — computes IDE connection status from MCP clients
  - useIDEIntegration.tsx — initializes IDE auto-connect and MCP config
  - useIdeAtMentioned.ts — listens for IDE @-mention notifications
  - useIdeLogging.ts — forwards IDE telemetry events to analytics
  - useIdeSelection.ts — tracks cursor/selection in the IDE
  - usePromptsFromClaudeInChrome.tsx — listens for prompts from Claude in Chrome extension

  In Elixir:
  - IDE connection status is computed from MCP client list in AppState
  - IDE integration initializes on session start via Session.init
  - @-mention and selection notifications arrive as MCP JSON-RPC notifications
    and are forwarded via PubSub
  - Claude in Chrome prompts arrive as MCP notifications and go into the
    message queue
  """

  require Logger

  @pubsub ClaudeCode.PubSub

  # ---------------------------------------------------------------------------
  # useIdeConnectionStatus — derive IDE connection status
  # ---------------------------------------------------------------------------

  @type ide_status :: :connected | :disconnected | :pending | nil

  @type ide_connection_result :: %{
          status: ide_status(),
          ide_name: String.t() | nil
        }

  @doc """
  Computes the IDE connection status from the list of MCP clients.

  Looks for a client named "ide" and reads its connection state.

  Replaces: useIdeConnectionStatus.ts
  """
  @spec get_ide_connection_status(mcp_clients :: [map()]) :: ide_connection_result()
  def get_ide_connection_status([]), do: %{status: nil, ide_name: nil}

  def get_ide_connection_status(mcp_clients) do
    case Enum.find(mcp_clients, &(&1.name == "ide")) do
      nil ->
        %{status: nil, ide_name: nil}

      ide_client ->
        ide_name = extract_ide_name(ide_client)

        status =
          case ide_client.type do
            :connected -> :connected
            :pending -> :pending
            _ -> :disconnected
          end

        %{status: status, ide_name: ide_name}
    end
  end

  defp extract_ide_name(%{config: %{type: type, ide_name: name}})
       when type in [:sse_ide, :ws_ide] and is_binary(name),
       do: name

  defp extract_ide_name(_), do: nil

  # ---------------------------------------------------------------------------
  # useIDEIntegration — IDE initialization
  # ---------------------------------------------------------------------------

  @doc """
  Initializes the IDE MCP integration based on configuration.

  Determines whether to auto-connect based on:
  - `autoConnectIde` global config flag
  - `auto_connect_ide_flag` runtime argument
  - Supported terminal detection
  - `CLAUDE_CODE_SSE_PORT` environment variable
  - `CLAUDE_CODE_AUTO_CONNECT_IDE` environment variable

  Returns `{:ok, mcp_config}` or `{:skip, reason}`.

  Replaces: useIDEIntegration.tsx
  """
  @spec initialize_ide_integration(opts :: map()) ::
          {:ok, map()} | {:skip, atom()}
  def initialize_ide_integration(opts \\ %{}) do
    auto_connect_flag = Map.get(opts, :auto_connect_ide_flag, false)
    ide_to_install = Map.get(opts, :ide_to_install_extension)
    global_config = ClaudeCode.Utils.Config.get_global_config()

    auto_connect_enabled =
      (Map.get(global_config, :auto_connect_ide, false) or
         auto_connect_flag or
         supported_terminal?() or
         System.get_env("CLAUDE_CODE_SSE_PORT") != nil or
         ide_to_install != nil or
         truthy_env?("CLAUDE_CODE_AUTO_CONNECT_IDE")) and
        not defined_falsy_env?("CLAUDE_CODE_AUTO_CONNECT_IDE")

    if auto_connect_enabled do
      ClaudeCode.Utils.Ide.initialize_ide_integration(opts)
    else
      {:skip, :auto_connect_disabled}
    end
  end

  # ---------------------------------------------------------------------------
  # useIdeAtMentioned — @-mention notifications from IDE
  # ---------------------------------------------------------------------------

  @type ide_at_mentioned :: %{
          file_path: String.t(),
          line_start: non_neg_integer() | nil,
          line_end: non_neg_integer() | nil
        }

  @doc """
  Registers a handler on the given IDE MCP client for @-mention notifications.
  When received, broadcasts `{:ide_at_mentioned, data}` on PubSub.

  Replaces: useIdeAtMentioned.ts
  """
  @spec register_at_mentioned_handler(
          session_id :: String.t(),
          ide_client :: map()
        ) :: :ok
  def register_at_mentioned_handler(session_id, ide_client) do
    ClaudeCode.MCP.Client.set_notification_handler(
      ide_client.pid,
      "at_mentioned",
      fn notification ->
        data = %{
          file_path: get_in(notification, [:params, :file_path]),
          line_start: get_in(notification, [:params, :line_start]),
          line_end: get_in(notification, [:params, :line_end])
        }

        Phoenix.PubSub.broadcast(
          @pubsub,
          "session:#{session_id}:ide",
          {:ide_at_mentioned, data}
        )
      end
    )
  end

  # ---------------------------------------------------------------------------
  # useIdeLogging — forward IDE telemetry to analytics
  # ---------------------------------------------------------------------------

  @doc """
  Registers a handler for IDE log_event notifications.
  Forwards each event to analytics with the `tengu_ide_` prefix.

  Replaces: useIdeLogging.ts
  """
  @spec register_ide_logging_handler(ide_client :: map()) :: :ok
  def register_ide_logging_handler(ide_client) do
    ClaudeCode.MCP.Client.set_notification_handler(
      ide_client.pid,
      "log_event",
      fn notification ->
        event_name = "tengu_ide_#{get_in(notification, [:params, :event_name])}"
        event_data = get_in(notification, [:params, :event_data]) || %{}
        ClaudeCode.Services.Analytics.log_event(event_name, event_data)
      end
    )
  end

  # ---------------------------------------------------------------------------
  # useIdeSelection — IDE cursor/selection tracking
  # ---------------------------------------------------------------------------

  @type selection_point :: %{line: non_neg_integer(), character: non_neg_integer()}

  @type ide_selection :: %{
          line_count: non_neg_integer(),
          line_start: non_neg_integer() | nil,
          text: String.t() | nil,
          file_path: String.t() | nil
        }

  @doc """
  Registers a handler for IDE selection_changed notifications.
  Broadcasts `{:ide_selection_changed, ide_selection()}` on PubSub.

  Replaces: useIdeSelection.ts
  """
  @spec register_selection_handler(
          session_id :: String.t(),
          ide_client :: map()
        ) :: :ok
  def register_selection_handler(session_id, ide_client) do
    ClaudeCode.MCP.Client.set_notification_handler(
      ide_client.pid,
      "selection_changed",
      fn notification ->
        selection = parse_ide_selection(notification)

        Phoenix.PubSub.broadcast(
          @pubsub,
          "session:#{session_id}:ide",
          {:ide_selection_changed, selection}
        )
      end
    )
  end

  defp parse_ide_selection(notification) do
    params = notification[:params] || %{}
    sel = params[:selection]
    text = params[:text]
    file_path = params[:file_path]

    line_count =
      if sel do
        abs(
          get_in(sel, [:end, :line]) -
            get_in(sel, [:start, :line])
        ) + 1
      else
        0
      end

    %{
      line_count: line_count,
      line_start: get_in(sel, [:start, :line]),
      text: text,
      file_path: file_path
    }
  end

  # ---------------------------------------------------------------------------
  # usePromptsFromClaudeInChrome — Chrome extension prompts
  # ---------------------------------------------------------------------------

  @doc """
  Registers a handler for Claude-in-Chrome prompt notifications.
  Enqueues the prompt into the message queue for processing.

  Replaces: usePromptsFromClaudeInChrome.tsx
  """
  @spec register_chrome_prompt_handler(
          session_id :: String.t(),
          chrome_client :: map()
        ) :: :ok
  def register_chrome_prompt_handler(session_id, chrome_client) do
    ClaudeCode.MCP.Client.set_notification_handler(
      chrome_client.pid,
      "notifications/message",
      fn notification ->
        params = notification[:params] || %{}
        prompt = params[:prompt]

        if is_binary(prompt) and prompt != "" do
          message = %{
            type: "user",
            content: build_chrome_content(params),
            source: :chrome_extension,
            tab_id: params[:tab_id]
          }

          ClaudeCode.Utils.MessageQueueManager.enqueue_pending_notification(
            session_id,
            message,
            :normal
          )
        end
      end
    )
  end

  defp build_chrome_content(%{prompt: prompt, image: nil}), do: [%{type: "text", text: prompt}]

  defp build_chrome_content(%{prompt: prompt, image: image}) when is_map(image) do
    [
      %{type: "text", text: prompt},
      %{
        type: "image",
        source: %{
          type: "base64",
          media_type: image[:media_type],
          data: image[:data]
        }
      }
    ]
  end

  defp build_chrome_content(%{prompt: prompt}), do: [%{type: "text", text: prompt}]

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp supported_terminal? do
    # Check if the current terminal supports IDE integration
    term = System.get_env("TERM_PROGRAM", "")
    term in ["iTerm.app", "vscode", "cursor", "windsurf"]
  end

  defp truthy_env?(name) do
    val = System.get_env(name, "")
    val not in ["", "0", "false", "no"]
  end

  defp defined_falsy_env?(name) do
    case System.get_env(name) do
      nil -> false
      val -> val in ["0", "false", "no"]
    end
  end
end
