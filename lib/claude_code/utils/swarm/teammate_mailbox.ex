defmodule ClaudeCode.Utils.Swarm.TeammateMailbox do
  @moduledoc """
  Inter-agent messaging for swarm teammates.

  Ported from: src/utils/teammateMailbox.ts

  ## Design

  The TypeScript source writes messages as JSON files under
  `~/.claude/teams/<team>/inbox/<recipient>/`.  Each agent polls this
  directory on every turn to process new mail.

  In Elixir we use a dual-path approach:

  1. **In-process path** (fast): If the recipient is a running
     `Agent.Server` in `ClaudeCode.AgentRegistry`, the message is delivered
     directly via `GenServer.call`.  No filesystem I/O, no polling, no
     lost-wake-up race.

  2. **Filesystem fallback path** (cross-process / tmux): If the recipient is
     not in the in-process registry (e.g. it is a tmux-based teammate or has
     not yet started), the message is written as JSON to the same directory
     layout the TypeScript source uses.  This ensures interoperability with
     tmux / iTerm2 backends and the existing session recovery logic.

  ## Message queuing

  For in-process recipients, `write/4` calls `Agent.Server.deliver_message/2`
  which appends the message to the server's `pending_messages` list.  The
  server drains this list between query turns (see `Agent.Server.run_turns/1`).

  If the target agent is currently mid-turn (busy), the message is queued and
  delivered after the current turn completes.  This is equivalent to the
  TypeScript `queuePendingMessage` logic in `LocalAgentTask.ts`.

  ## Structured messages

  Structured control messages (shutdown requests, plan approvals, permission
  requests) are serialised as JSON strings and written to the mailbox just
  like plain text.  The receiving agent parses the JSON and dispatches
  accordingly.

  ## Filesystem layout (fallback)

  ```
  ~/.claude/teams/<team_name>/
  └── inbox/
      └── <recipient_name>/
          ├── <timestamp>-<rand>.json    ← a single mail item
          └── ...
  ```

  Each item file contains:

  ```json
  {
    "from": "sender-name",
    "text": "...",
    "summary": "optional preview",
    "timestamp": "2024-01-01T00:00:00Z",
    "color": "#hexcolor"
  }
  ```
  """

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.AgentRegistry

  require Logger

  # Maximum age of unread messages before they are pruned (24 hours).
  @max_message_age_ms 86_400_000

  # ── Types ─────────────────────────────────────────────────────────────────

  @type message :: %{
          from: String.t(),
          text: String.t(),
          summary: String.t() | nil,
          timestamp: String.t(),
          color: String.t() | nil
        }

  @type read_result :: {:ok, [message()]} | {:error, term()}

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Write a plain-text message to a recipient.

  Tries the in-process registry first; falls back to filesystem mailbox.

  ## Parameters
  - `recipient` — teammate name (e.g. `"researcher"`)
  - `sender` — sending agent's name
  - `text` — message body
  - `summary` — short preview string (5-10 words)
  - `team_name` — team name used to locate the mailbox directory
  """
  @spec write(String.t(), String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          :ok | {:error, term()}
  def write(recipient, sender, text, summary \\ nil, team_name \\ nil) do
    case lookup_in_process(recipient) do
      {:ok, agent_id} ->
        # Deliver directly to the in-process agent.
        case AgentServer.deliver_message(agent_id, text) do
          :ok -> :ok
          {:error, :not_running} -> write_to_fs(recipient, sender, text, summary, team_name)
          {:error, :not_found} -> write_to_fs(recipient, sender, text, summary, team_name)
        end

      :not_found ->
        write_to_fs(recipient, sender, text, summary, team_name)
    end
  end

  @doc """
  Write a structured control message to a recipient.

  The `payload` map is JSON-encoded and sent as the `text` field.
  Structured messages are always routed through the appropriate path
  (in-process or filesystem) based on recipient availability.
  """
  @spec write_structured(String.t(), String.t(), map(), String.t() | nil) ::
          :ok | {:error, term()}
  def write_structured(recipient, sender, payload, team_name \\ nil) do
    text =
      case Jason.encode(payload) do
        {:ok, json} -> json
        {:error, reason} -> {:error, "Failed to encode structured message: #{reason}"}
      end

    case text do
      {:error, _} = err -> err
      json -> write(recipient, sender, json, nil, team_name)
    end
  end

  @doc """
  Read and consume all pending messages for `recipient` from the filesystem
  mailbox.

  Returns messages sorted oldest-first.  Each returned message is immediately
  deleted from disk so it is not delivered twice.

  For in-process agents there is no filesystem mailbox — in-process messages
  are delivered synchronously via `deliver_message/2` and never written to disk.
  """
  @spec read_and_consume(String.t(), String.t() | nil) :: read_result()
  def read_and_consume(recipient, team_name \\ nil) do
    inbox_dir = inbox_path(recipient, team_name)

    case File.ls(inbox_dir) do
      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, "Failed to read mailbox for #{recipient}: #{reason}"}

      {:ok, files} ->
        json_files = Enum.filter(files, &String.ends_with?(&1, ".json"))

        messages =
          json_files
          |> Enum.sort()
          |> Enum.flat_map(fn file ->
            path = Path.join(inbox_dir, file)

            case read_message_file(path) do
              {:ok, msg} ->
                File.rm(path)
                [msg]

              {:error, reason} ->
                Logger.warning("[TeammateMailbox] Failed to read #{path}: #{reason}")
                []
            end
          end)

        {:ok, messages}
    end
  end

  @doc """
  Peek at pending messages without consuming them.

  Used by the team lead to check for idle notifications and permission
  requests without removing them from the mailbox.
  """
  @spec peek(String.t(), String.t() | nil) :: read_result()
  def peek(recipient, team_name \\ nil) do
    inbox_dir = inbox_path(recipient, team_name)

    case File.ls(inbox_dir) do
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, reason}
      {:ok, files} ->
        messages =
          files
          |> Enum.filter(&String.ends_with?(&1, ".json"))
          |> Enum.sort()
          |> Enum.flat_map(fn file ->
            case read_message_file(Path.join(inbox_dir, file)) do
              {:ok, msg} -> [msg]
              _ -> []
            end
          end)

        {:ok, messages}
    end
  end

  @doc """
  Return all team member names by reading the TeamFile.

  Used by SendMessage broadcast to enumerate recipients.
  """
  @spec list_team_members(String.t() | nil) :: {:ok, [String.t()]} | {:error, term()}
  def list_team_members(nil), do: {:error, "No team name provided"}

  def list_team_members(team_name) do
    case ClaudeCode.Utils.Swarm.TeamFile.read(team_name) do
      nil ->
        {:error, "Team #{team_name} not found"}

      %ClaudeCode.Utils.Swarm.TeamFile{members: members} ->
        names = Enum.map(members, & &1.name)
        {:ok, names}
    end
  end

  @doc """
  Create an idle notification payload.

  Mirrors `createIdleNotification` from the TS source.  Sent by teammates to
  the team lead's mailbox when they finish their current turn.
  """
  @spec idle_notification(String.t(), keyword()) :: map()
  def idle_notification(agent_name, opts \\ []) do
    %{
      "type" => "idle_notification",
      "from" => agent_name,
      "idle_reason" => Keyword.get(opts, :idle_reason, "available"),
      "summary" => Keyword.get(opts, :summary),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  @doc """
  Prune filesystem mailbox messages older than `@max_message_age_ms`.

  Run periodically to prevent inbox directories from growing unboundedly.
  """
  @spec prune_old_messages(String.t(), String.t() | nil) :: {:ok, non_neg_integer()}
  def prune_old_messages(recipient, team_name \\ nil) do
    inbox_dir = inbox_path(recipient, team_name)
    cutoff = System.system_time(:millisecond) - @max_message_age_ms

    with {:ok, files} <- File.ls(inbox_dir) do
      pruned =
        files
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.reduce(0, fn file, count ->
          path = Path.join(inbox_dir, file)

          case File.stat(path) do
            {:ok, %{mtime: mtime}} ->
              naive = NaiveDateTime.from_erl!(mtime)
              dt = DateTime.from_naive!(naive, "Etc/UTC")
              mtime_ms = DateTime.to_unix(dt, :millisecond)

              if mtime_ms < cutoff do
                File.rm(path)
                count + 1
              else
                count
              end

            _ ->
              count
          end
        end)

      {:ok, pruned}
    else
      {:error, :enoent} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  # Attempt to resolve a recipient name to an in-process agent ID.
  defp lookup_in_process(recipient) do
    case Registry.lookup(AgentRegistry, "name:#{recipient}") do
      [{_pid, %{agent_id: agent_id}}] ->
        {:ok, agent_id}

      [] ->
        # Try raw ID lookup in case the caller already has the hex ID.
        case Registry.lookup(AgentRegistry, recipient) do
          [{_pid, _}] -> {:ok, recipient}
          [] -> :not_found
        end
    end
  end

  # Write a message to the filesystem mailbox for a recipient.
  defp write_to_fs(recipient, sender, text, summary, team_name) do
    inbox_dir = inbox_path(recipient, team_name)
    :ok = File.mkdir_p!(inbox_dir)

    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
    rand = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    epoch_ms = System.system_time(:millisecond)
    filename = "#{epoch_ms}-#{rand}.json"

    payload = %{
      "from" => sender,
      "text" => text,
      "summary" => summary,
      "timestamp" => timestamp
    }

    case Jason.encode(payload) do
      {:ok, json} ->
        File.write(Path.join(inbox_dir, filename), json)

      {:error, reason} ->
        {:error, "Failed to encode message: #{reason}"}
    end
  end

  # Read a single message file and return a parsed message struct.
  defp read_message_file(path) do
    with {:ok, content} <- File.read(path),
         {:ok, decoded} <- Jason.decode(content) do
      {:ok,
       %{
         from: Map.get(decoded, "from", "unknown"),
         text: Map.get(decoded, "text", ""),
         summary: Map.get(decoded, "summary"),
         timestamp: Map.get(decoded, "timestamp", ""),
         color: Map.get(decoded, "color")
       }}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # Build the filesystem path for a recipient's inbox directory.
  defp inbox_path(recipient, nil) do
    teams_base = teams_dir()
    # Without a team name we can't place the inbox — use a session-level fallback.
    Path.join([teams_base, "_session", "inbox", safe_name(recipient)])
  end

  defp inbox_path(recipient, team_name) do
    teams_base = teams_dir()
    safe_team = safe_name(team_name)
    safe_recipient = safe_name(recipient)
    Path.join([teams_base, safe_team, "inbox", safe_recipient])
  end

  defp teams_dir do
    home = System.get_env("HOME", "/tmp")
    Path.join([home, ".claude", "teams"])
  end

  defp safe_name(name) do
    name
    |> String.replace(~r/[^a-zA-Z0-9_\-]/, "-")
    |> String.downcase()
  end
end
