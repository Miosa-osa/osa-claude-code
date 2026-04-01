defmodule ClaudeCode.Remote.MessageAdapter do
  @moduledoc """
  Converts SDK messages from CCR wire format to internal REPL message types.

  The CCR backend sends SDK-format messages (`SDKMessage`) over the WebSocket.
  The REPL expects internal `Message` maps for rendering. This adapter bridges
  the two representations.

  ## Message type mapping

  | SDK type         | Internal type                          | Notes                             |
  |------------------|----------------------------------------|-----------------------------------|
  | `assistant`      | `%{type: :assistant, ...}`             | Direct conversion                 |
  | `user`           | `%{type: :user, ...}` or `:ignored`    | See `convert_tool_results` opt    |
  | `stream_event`   | `%{type: :stream_event, ...}`          | Streaming partial responses       |
  | `result`         | `%{type: :system, ...}` or `:ignored`  | Only errors shown                 |
  | `system`         | `%{type: :system, ...}` or `:ignored`  | init/status/compact_boundary      |
  | `tool_progress`  | `%{type: :system, ...}`                | Progress notification             |
  | `auth_status`    | `:ignored`                             |                                   |
  | `tool_use_summary` | `:ignored`                           |                                   |
  | `rate_limit_event` | `:ignored`                           |                                   |

  ## Options

  - `convert_tool_results` — convert `user` messages with `tool_result` content
    blocks into internal user messages. Used by direct-connect mode where tool
    results flow from the remote server and need to render locally.
  - `convert_user_text_messages` — convert user-typed text messages. Used when
    converting historical events where the REPL didn't add the messages locally.
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type convert_opts :: %{
          optional(:convert_tool_results) => boolean(),
          optional(:convert_user_text_messages) => boolean()
        }

  @type converted ::
          {:message, map()}
          | {:stream_event, map()}
          | :ignored

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Convert an SDK message map to the internal REPL format.

  Returns `{:message, msg}`, `{:stream_event, event}`, or `:ignored`.
  """
  @spec convert(map(), convert_opts()) :: converted()
  def convert(%{"type" => type} = msg, opts \\ %{}) do
    case type do
      "assistant" ->
        {:message, convert_assistant(msg)}

      "user" ->
        convert_user(msg, opts)

      "stream_event" ->
        {:stream_event, %{type: :stream_event, event: msg["event"]}}

      "result" ->
        convert_result(msg)

      "system" ->
        convert_system(msg)

      "tool_progress" ->
        {:message, convert_tool_progress(msg)}

      t when t in ["auth_status", "tool_use_summary", "rate_limit_event"] ->
        Logger.debug("[remote:adapter] Ignoring #{t} message")
        :ignored

      unknown ->
        Logger.debug("[remote:adapter] Unknown message type: #{unknown}")
        :ignored
    end
  end

  def convert(%{} = msg, opts), do: convert(Map.new(msg, fn {k, v} -> {to_string(k), v} end), opts)

  @doc "Returns true when the SDK message indicates the session has ended."
  @spec session_end?(map()) :: boolean()
  def session_end?(%{"type" => "result"}), do: true
  def session_end?(_), do: false

  @doc "Returns true when the result message indicates success."
  @spec success_result?(map()) :: boolean()
  def success_result?(%{"type" => "result", "subtype" => "success"}), do: true
  def success_result?(_), do: false

  @doc "Extract the result text from a successful result message."
  @spec get_result_text(map()) :: String.t() | nil
  def get_result_text(%{"type" => "result", "subtype" => "success", "result" => text})
      when is_binary(text),
      do: text

  def get_result_text(_), do: nil

  # ---------------------------------------------------------------------------
  # Private converters
  # ---------------------------------------------------------------------------

  defp convert_assistant(msg) do
    %{
      type: :assistant,
      message: msg["message"],
      uuid: msg["uuid"],
      request_id: nil,
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
      error: msg["error"]
    }
  end

  defp convert_user(msg, opts) do
    content = get_in(msg, ["message", "content"])

    is_tool_result =
      is_list(content) and
        Enum.any?(content, fn b -> is_map(b) and b["type"] == "tool_result" end)

    cond do
      Map.get(opts, :convert_tool_results) and is_tool_result ->
        user_msg = %{
          type: :user,
          message: %{"role" => "user", "content" => content},
          tool_use_result: msg["tool_use_result"],
          uuid: msg["uuid"],
          timestamp: msg["timestamp"] || DateTime.utc_now() |> DateTime.to_iso8601()
        }
        {:message, user_msg}

      Map.get(opts, :convert_user_text_messages) and not is_tool_result ->
        cond do
          is_binary(content) or is_list(content) ->
            user_msg = %{
              type: :user,
              message: %{"role" => "user", "content" => content},
              tool_use_result: msg["tool_use_result"],
              uuid: msg["uuid"],
              timestamp: msg["timestamp"] || DateTime.utc_now() |> DateTime.to_iso8601()
            }
            {:message, user_msg}

          true ->
            :ignored
        end

      true ->
        :ignored
    end
  end

  defp convert_result(%{"subtype" => "success"}), do: :ignored

  defp convert_result(msg) do
    errors = msg["errors"] || []
    content = Enum.join(errors, ", ")
    content = if content == "", do: "Unknown error", else: content

    system_msg = %{
      type: :system,
      subtype: :informational,
      content: content,
      level: :warning,
      uuid: msg["uuid"],
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    {:message, system_msg}
  end

  defp convert_system(%{"subtype" => "init"} = msg) do
    system_msg = %{
      type: :system,
      subtype: :informational,
      content: "Remote session initialized (model: #{msg["model"]})",
      level: :info,
      uuid: msg["uuid"],
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    {:message, system_msg}
  end

  defp convert_system(%{"subtype" => "status"} = msg) do
    status = msg["status"]

    if status do
      content =
        case status do
          "compacting" -> "Compacting conversation…"
          other -> "Status: #{other}"
        end

      system_msg = %{
        type: :system,
        subtype: :informational,
        content: content,
        level: :info,
        uuid: msg["uuid"],
        timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      {:message, system_msg}
    else
      :ignored
    end
  end

  defp convert_system(%{"subtype" => "compact_boundary"} = msg) do
    system_msg = %{
      type: :system,
      subtype: :compact_boundary,
      content: "Conversation compacted",
      level: :info,
      uuid: msg["uuid"],
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
      compact_metadata: msg["compact_metadata"]
    }

    {:message, system_msg}
  end

  defp convert_system(%{"subtype" => subtype}) do
    Logger.debug("[remote:adapter] Ignoring system message subtype: #{subtype}")
    :ignored
  end

  defp convert_system(_), do: :ignored

  defp convert_tool_progress(msg) do
    elapsed = msg["elapsed_time_seconds"]
    tool_name = msg["tool_name"]
    tool_use_id = msg["tool_use_id"]

    %{
      type: :system,
      subtype: :informational,
      content: "Tool #{tool_name} running for #{elapsed}s…",
      level: :info,
      uuid: msg["uuid"],
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
      tool_use_id: tool_use_id
    }
  end
end
