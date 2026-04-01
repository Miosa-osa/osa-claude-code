defmodule ClaudeCode.Commands.Session do
  @moduledoc """
  Session command — lists, switches, and deletes sessions.

  Ported from: src/commands/session/index.ts + src/commands/session/session.tsx

  In the TypeScript source this command is only enabled when the process is
  running in remote mode (`getIsRemoteMode()`) and its primary UI is a QR
  code + URL display for the current remote session bridge.

  In this Elixir port the command is generalised to provide session management
  operations that are useful in both local and remote modes:

    /session           — show the current session info (id, title, cwd)
    /session list      — list recent sessions for the current project
    /session switch <id_or_title> — switch to another session (delegates to /resume)
    /session delete <id>          — delete a session file from disk
    /session info [id]            — show detailed info for a session

  ## Return values

  `{:session_info, %{session_id, title, cwd, message_count}}`
  `{:session_list, [%{session_id, title, cwd, message_count, modified}]}`
  `{:session_switch, session_id}` — host should call /resume
  `{:session_deleted, session_id}`
  `{:error, String.t()}`
  """

  @behaviour ClaudeCode.Commands.Command

  alias ClaudeCode.Utils.SessionStorage

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/session"

  @impl true
  def description, do: "Show or manage the current session"

  @impl true
  def aliases, do: ["remote"]

  @impl true
  def execute(args, context) do
    arg = case args && String.trim(args) do
      "" -> nil
      nil -> nil
      a -> a
    end

    case parse_subcommand(arg) do
      {:show, nil} -> show_current_session(context)
      {:list, _} -> list_sessions(context)
      {:switch, target} -> switch_session(target, context)
      {:delete, id} -> delete_session(id, context)
      {:info, maybe_id} -> show_session_info(maybe_id, context)
      {:help, _} -> show_help()
      {:unknown, sub} -> {:error, "Unknown subcommand: #{sub}. Try /session list, /session switch <id>, /session delete <id>."}
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp parse_subcommand(nil), do: {:show, nil}
  defp parse_subcommand(arg) do
    case String.split(arg, ~r/\s+/, parts: 2) do
      ["list"] -> {:list, nil}
      ["list", rest] -> {:list, rest}
      ["switch", target] -> {:switch, target}
      ["delete", id] -> {:delete, id}
      ["info"] -> {:info, nil}
      ["info", id] -> {:info, id}
      ["help"] -> {:help, nil}
      [sub | _] -> {:unknown, sub}
    end
  end

  defp show_current_session(context) do
    session_id = Map.get(context, :session_id, "unknown")
    cwd = Map.get(context, :original_cwd, File.cwd!())
    message_count = length(Map.get(context, :messages, []))

    title =
      case SessionStorage.get_session_metadata(session_id) do
        {:ok, %{custom_title: t}} when is_binary(t) -> t
        _ -> nil
      end

    remote_url = Map.get(context, :remote_url)

    info = %{
      session_id: session_id,
      title: title,
      cwd: cwd,
      message_count: message_count,
      remote_url: remote_url
    }

    {:session_info, info}
  end

  defp list_sessions(context) do
    cwd = Map.get(context, :original_cwd, File.cwd!())
    current_session_id = Map.get(context, :session_id)

    case SessionStorage.list_sessions(cwd) do
      {:ok, sessions} ->
        entries =
          sessions
          |> Enum.reject(fn s -> Map.get(s, :is_sidechain, false) end)
          |> Enum.map(fn s ->
            %{
              session_id: Map.get(s, :session_id),
              title: Map.get(s, :custom_title),
              cwd: Map.get(s, :working_directory, cwd),
              message_count: Map.get(s, :message_count, 0),
              modified: Map.get(s, :modified),
              current: Map.get(s, :session_id) == current_session_id
            }
          end)

        {:session_list, entries}

      {:error, reason} ->
        {:error, "Failed to list sessions: #{inspect(reason)}"}
    end
  end

  defp switch_session(target, context) do
    # Delegate to the resume command logic.
    resume_cmd = ClaudeCode.Commands.Resume
    case resume_cmd.execute(target, context) do
      {:resume, session_id, _log, _entrypoint} ->
        {:session_switch, session_id}

      {:ok, :resumed} ->
        {:session_switch, target}

      {:error, reason} ->
        {:error, reason}

      {:show_picker, _logs} ->
        {:error, "Please provide a session ID or title to switch to."}

      other ->
        other
    end
  end

  defp delete_session(id, context) do
    cwd = Map.get(context, :original_cwd, File.cwd!())
    current_session_id = Map.get(context, :session_id)

    if id == current_session_id do
      {:error, "Cannot delete the currently active session. Use /clear to start a new session first."}
    else
      case SessionStorage.delete_session(id, cwd) do
        :ok -> {:session_deleted, id}
        {:error, :not_found} -> {:error, "Session #{id} not found."}
        {:error, reason} -> {:error, "Failed to delete session: #{inspect(reason)}"}
      end
    end
  end

  defp show_session_info(nil, context) do
    show_current_session(context)
  end

  defp show_session_info(id, context) do
    cwd = Map.get(context, :original_cwd, File.cwd!())

    case SessionStorage.get_session_metadata(id) do
      {:ok, meta} ->
        {:session_info,
         %{
           session_id: id,
           title: Map.get(meta, :custom_title),
           cwd: Map.get(meta, :working_directory, cwd),
           message_count: Map.get(meta, :message_count, 0),
           modified: Map.get(meta, :modified),
           remote_url: nil
         }}

      {:error, _} ->
        {:error, "Session #{id} not found."}
    end
  end

  defp show_help do
    help_text = """
    Session management commands:

      /session              Show current session info
      /session list         List recent sessions
      /session switch <id>  Switch to another session
      /session delete <id>  Delete a session
      /session info [id]    Show session details
    """

    {:ok, String.trim(help_text)}
  end
end
