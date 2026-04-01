defmodule ClaudeCode.Tools.SendMessage do
  @moduledoc """
  SendMessageTool — send a message to a running agent or broadcast to all teammates.

  Ported from: src/tools/SendMessageTool/SendMessageTool.ts

  ## Overview

  The TypeScript source uses a filesystem-based mailbox: each agent polls a
  directory under `~/.claude/teams/<team>/inbox/<name>/`.  In Elixir there is
  no need for this indirection: all agents in a team live in the same BEAM VM
  under `ClaudeCode.Agent.Supervisor` and are findable via `ClaudeCode.AgentRegistry`.

  `SendMessage` therefore:

  1. Looks up the recipient agent in `AgentRegistry` (by name or raw ID).
  2. Calls `ClaudeCode.Agent.Server.deliver_message/2` directly.
  3. Falls back to the `TeammateMailbox` for cross-process teammates (tmux mode).

  ## Structured messages

  In addition to plain text the tool accepts structured control messages:

  | `type` | Direction | Purpose |
  |---|---|---|
  | `shutdown_request` | lead → teammate | Ask a teammate to stop when safe |
  | `shutdown_response` | teammate → `team-lead` | Accept or reject a shutdown |
  | `plan_approval_response` | lead → teammate | Approve or reject a plan submission |

  ## Broadcast

  Setting `to: "*"` delivers `message` to every teammate except the sender.
  Only plain-text messages can be broadcast (structured messages require a
  named recipient so the request/response correlation is unambiguous).
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.Utils.Swarm.TeammateMailbox

  require Logger

  @send_message_tool_name "SendMessage"

  # ── Tool metadata ──────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: @send_message_tool_name

  @impl ClaudeCode.Tool
  def description, do: "Send a message to a running agent or broadcast to all teammates"

  @impl ClaudeCode.Tool
  def search_hint, do: "send messages to agent teammates (swarm protocol)"

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: 100_000

  @impl ClaudeCode.Tool
  def should_defer?, do: true

  @impl ClaudeCode.Tool
  def read_only?(%{"message" => message}) when is_binary(message), do: true
  def read_only?(_), do: false

  # ── Input schema ───────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "to" => %{
          "type" => "string",
          "description" =>
            "Recipient: teammate name, agent ID, or \"*\" for broadcast to all teammates"
        },
        "message" => %{
          "description" => "Message content — plain text string or a structured control message",
          "oneOf" => [
            %{"type" => "string", "description" => "Plain text message content"},
            %{
              "type" => "object",
              "description" => "Structured control message",
              "properties" => %{
                "type" => %{
                  "type" => "string",
                  "enum" => ["shutdown_request", "shutdown_response", "plan_approval_response"]
                }
              },
              "required" => ["type"]
            }
          ]
        },
        "summary" => %{
          "type" => "string",
          "description" =>
            "5-10 word summary shown as a preview in the UI (required when message is a string)"
        }
      },
      "required" => ["to", "message"]
    }
  end

  # ── Permissions ────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  # Bridge messages require explicit user consent because they travel via
  # Anthropic's servers to a potentially different machine — prompt injection
  # risk.  This mirrors the TypeScript safetyCheck in checkPermissions.
  def check_permissions(%{"to" => "bridge:" <> session_id}, _context) do
    {:ask,
     "Send a message to Remote Control session bridge:#{session_id}? " <>
       "It arrives as a user prompt on the receiving Claude (possibly another machine) via Anthropic's servers."}
  end

  def check_permissions(_params, _context), do: :allow

  # ── Validation ─────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(%{"to" => to}, _context) when byte_size(to) == 0 do
    {:error, "to must not be empty", 9}
  end

  # UDS cross-session send: `uds:<socket-path>` scheme.
  # Only plain-text messages are accepted over UDS.  Structured messages cannot
  # be sent cross-session (no request/response correlation on the other side).
  def validate_input(%{"to" => "uds:" <> _, "message" => message}, _context)
      when is_map(message) do
    {:error, "structured messages cannot be sent cross-session — only plain text", 9}
  end

  def validate_input(%{"to" => "uds:" <> target}, _context) do
    if String.trim(target) == "" do
      {:error, "address target must not be empty", 9}
    else
      :ok
    end
  end

  # Bridge (Remote Control) cross-session send: `bridge:<session-id>` scheme.
  # Requires plain-text messages only and an active REPL bridge connection.
  def validate_input(%{"to" => "bridge:" <> _, "message" => message}, _context)
      when is_map(message) do
    {:error, "structured messages cannot be sent cross-session — only plain text", 9}
  end

  def validate_input(%{"to" => "bridge:" <> target}, context) do
    cond do
      String.trim(target) == "" ->
        {:error, "address target must not be empty", 9}

      not bridge_connected?(context) ->
        {:error,
         "Remote Control is not connected — cannot send to a bridge: target. " <>
           "Reconnect with /remote-control first.",
         9}

      true ->
        :ok
    end
  end

  def validate_input(%{"to" => to}, _context) when is_binary(to) do
    if String.contains?(to, "@") do
      {:error, "to must be a bare teammate name or \"*\" — there is only one team per session",
       9}
    else
      :ok
    end
  end

  def validate_input(%{"to" => "*", "message" => message}, _context) when is_map(message) do
    {:error, "structured messages cannot be broadcast (to: \"*\")", 9}
  end

  def validate_input(
        %{
          "to" => to,
          "message" => %{"type" => "shutdown_response"},
          "approve" => false,
          "reason" => reason
        },
        _context
      )
      when to == "team-lead" do
    if is_binary(reason) and byte_size(reason) > 0 do
      :ok
    else
      {:error, "reason is required when rejecting a shutdown request", 9}
    end
  end

  def validate_input(%{"to" => to, "message" => %{"type" => "shutdown_response"}}, _context)
      when to != "team-lead" do
    {:error, "shutdown_response must be sent to \"team-lead\"", 9}
  end

  def validate_input(%{"to" => _to, "message" => message, "summary" => summary}, _context)
      when is_binary(message) do
    if is_binary(summary) and byte_size(String.trim(summary)) > 0 do
      :ok
    else
      {:error, "summary is required when message is a string", 9}
    end
  end

  def validate_input(_params, _context), do: :ok

  # ── Execution ─────────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  # Bridge (Remote Control) routing: `bridge:<session-id>` — cross-node via
  # Anthropic's servers.  In Elixir we delegate to the optional
  # `ClaudeCode.Bridge.Client` module; if it is not loaded we return an error
  # rather than crashing, matching the "not connected" guard in validate_input.
  def execute(%{"to" => "bridge:" <> session_id, "message" => message}, _context)
      when is_binary(message) do
    case bridge_send(session_id, message) do
      :ok ->
        {:ok, ClaudeCode.Tool.ok_result(%{"success" => true, "message" => "\"#{message}\" → bridge:#{session_id}"})}

      {:error, reason} ->
        {:ok, ClaudeCode.Tool.ok_result(%{"success" => false, "message" => "Failed to send to bridge:#{session_id}: #{reason}"})}
    end
  end

  # UDS routing: `uds:<socket-path>` — cross-process on the same host.
  # Delegates to the optional `ClaudeCode.Utils.UDSClient` module.
  def execute(%{"to" => "uds:" <> socket_path, "message" => message}, _context)
      when is_binary(message) do
    case uds_send(socket_path, message) do
      :ok ->
        {:ok, ClaudeCode.Tool.ok_result(%{"success" => true, "message" => "\"#{message}\" → uds:#{socket_path}"})}

      {:error, reason} ->
        {:ok, ClaudeCode.Tool.ok_result(%{"success" => false, "message" => "Failed to send to uds:#{socket_path}: #{reason}"})}
    end
  end

  def execute(%{"to" => "*", "message" => message} = params, context)
      when is_binary(message) do
    summary = Map.get(params, "summary")
    handle_broadcast(message, summary, context)
  end

  def execute(%{"to" => to, "message" => message} = params, context) when is_binary(message) do
    summary = Map.get(params, "summary")
    handle_text_message(to, message, summary, context)
  end

  def execute(%{"to" => to, "message" => %{"type" => type} = msg}, context) do
    handle_structured_message(type, to, msg, context)
  end

  # ── Private: text messages ─────────────────────────────────────────────────

  defp handle_text_message(to, message, summary, context) do
    sender_name = current_agent_name(context)

    # Priority 1: in-process agent registered in AgentRegistry by name.
    case lookup_agent(to, context) do
      {:found_in_process, agent_id} ->
        result = AgentServer.deliver_message(agent_id, message)
        build_text_result(result, sender_name, to, message, summary)

      :not_found ->
        # Priority 2: filesystem mailbox for tmux-based teammates.
        case TeammateMailbox.write(to, sender_name, message, summary, team_name(context)) do
          :ok ->
            {:ok,
             ClaudeCode.Tool.ok_result(%{
               "success" => true,
               "message" => "Message delivered to #{to}'s inbox",
               "routing" => %{
                 "sender" => sender_name,
                 "target" => "@#{to}",
                 "summary" => summary,
                 "content" => message
               }
             })}

          {:error, reason} ->
            {:ok,
             ClaudeCode.Tool.ok_result(%{
               "success" => false,
               "message" => "Failed to deliver message to #{to}: #{reason}"
             })}
        end
    end
  end

  defp handle_broadcast(message, summary, context) do
    team = team_name(context)
    sender_name = current_agent_name(context)

    case TeammateMailbox.list_team_members(team) do
      {:ok, []} ->
        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "success" => true,
           "message" => "No teammates to broadcast to",
           "recipients" => []
         })}

      {:ok, members} ->
        recipients =
          members
          |> Enum.reject(fn name ->
            String.downcase(name) == String.downcase(sender_name)
          end)

        for recipient <- recipients do
          # Try in-process first, fall back to mailbox.
          case lookup_agent(recipient, context) do
            {:found_in_process, agent_id} ->
              AgentServer.deliver_message(agent_id, message)

            :not_found ->
              TeammateMailbox.write(recipient, sender_name, message, summary, team)
          end
        end

        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "success" => true,
           "message" =>
             "Message broadcast to #{length(recipients)} teammate(s): #{Enum.join(recipients, ", ")}",
           "recipients" => recipients,
           "routing" => %{
             "sender" => sender_name,
             "target" => "@team",
             "summary" => summary,
             "content" => message
           }
         })}

      {:error, reason} ->
        {:error, "Could not list team members: #{reason}"}
    end
  end

  # ── Private: structured messages ──────────────────────────────────────────

  defp handle_structured_message("shutdown_request", to, msg, context) do
    reason = Map.get(msg, "reason")
    sender_name = current_agent_name(context)
    request_id = generate_request_id("shutdown", to)
    team = team_name(context)

    shutdown_msg = %{
      "type" => "shutdown_request",
      "request_id" => request_id,
      "from" => sender_name,
      "reason" => reason,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    case TeammateMailbox.write_structured(to, sender_name, shutdown_msg, team) do
      :ok ->
        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "success" => true,
           "message" => "Shutdown request sent to #{to}. Request ID: #{request_id}",
           "request_id" => request_id,
           "target" => to
         })}

      {:error, reason} ->
        {:error, "Failed to send shutdown request: #{reason}"}
    end
  end

  defp handle_structured_message("shutdown_response", _to, msg, context) do
    request_id = Map.fetch!(msg, "request_id")
    approve = Map.get(msg, "approve", false)
    reason = Map.get(msg, "reason")
    agent_name = current_agent_name(context)
    team = team_name(context)

    if approve do
      handle_shutdown_approval(request_id, agent_name, team, context)
    else
      handle_shutdown_rejection(request_id, reason, agent_name, team)
    end
  end

  defp handle_structured_message("plan_approval_response", to, msg, context) do
    request_id = Map.fetch!(msg, "request_id")
    approve = Map.get(msg, "approve", false)
    feedback = Map.get(msg, "feedback")

    if approve do
      handle_plan_approval(to, request_id, context)
    else
      handle_plan_rejection(to, request_id, feedback || "Plan needs revision", context)
    end
  end

  defp handle_structured_message(unknown_type, _to, _msg, _context) do
    {:error, "Unknown structured message type: #{unknown_type}"}
  end

  # ── Private: shutdown handling ─────────────────────────────────────────────

  defp handle_shutdown_approval(request_id, agent_name, team, context) do
    approval_msg = %{
      "type" => "shutdown_response",
      "request_id" => request_id,
      "from" => agent_name,
      "approved" => true,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    TeammateMailbox.write_structured("team-lead", agent_name, approval_msg, team)

    # For in-process agents: abort their controller directly.
    case lookup_agent(agent_name, context) do
      {:found_in_process, agent_id} ->
        AgentServer.shutdown(agent_id)

      :not_found ->
        :ok
    end

    {:ok,
     ClaudeCode.Tool.ok_result(%{
       "success" => true,
       "message" =>
         "Shutdown approved. Sent confirmation to team-lead. Agent #{agent_name} is now exiting.",
       "request_id" => request_id
     })}
  end

  defp handle_shutdown_rejection(request_id, reason, agent_name, team) do
    rejection_msg = %{
      "type" => "shutdown_response",
      "request_id" => request_id,
      "from" => agent_name,
      "approved" => false,
      "reason" => reason,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    TeammateMailbox.write_structured("team-lead", agent_name, rejection_msg, team)

    {:ok,
     ClaudeCode.Tool.ok_result(%{
       "success" => true,
       "message" =>
         "Shutdown rejected. Reason: \"#{reason}\". #{agent_name} will continue working.",
       "request_id" => request_id
     })}
  end

  # ── Private: plan approval handling ───────────────────────────────────────

  defp handle_plan_approval(recipient, request_id, context) do
    team = team_name(context)
    sender = current_agent_name(context)

    approval_msg = %{
      "type" => "plan_approval_response",
      "request_id" => request_id,
      "approved" => true,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    case TeammateMailbox.write_structured(recipient, sender, approval_msg, team) do
      :ok ->
        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "success" => true,
           "message" =>
             "Plan approved for #{recipient}. They will receive the approval and can proceed.",
           "request_id" => request_id
         })}

      {:error, reason} ->
        {:error, "Failed to send plan approval: #{reason}"}
    end
  end

  defp handle_plan_rejection(recipient, request_id, feedback, context) do
    team = team_name(context)
    sender = current_agent_name(context)

    rejection_msg = %{
      "type" => "plan_approval_response",
      "request_id" => request_id,
      "approved" => false,
      "feedback" => feedback,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    case TeammateMailbox.write_structured(recipient, sender, rejection_msg, team) do
      :ok ->
        {:ok,
         ClaudeCode.Tool.ok_result(%{
           "success" => true,
           "message" => "Plan rejected for #{recipient} with feedback: \"#{feedback}\"",
           "request_id" => request_id
         })}

      {:error, reason} ->
        {:error, "Failed to send plan rejection: #{reason}"}
    end
  end

  # ── Private: helpers ───────────────────────────────────────────────────────

  # Look up a recipient agent: first by name in AgentRegistry, then by raw ID.
  # Returns {:found_in_process, agent_id} or :not_found.
  defp lookup_agent(to, _context) do
    # Try name-based lookup first.
    case Registry.lookup(ClaudeCode.AgentRegistry, "name:#{to}") do
      [{_pid, %{agent_id: agent_id}}] ->
        {:found_in_process, agent_id}

      [] ->
        # Try raw ID lookup (caller may pass the hex ID directly).
        case Registry.lookup(ClaudeCode.AgentRegistry, to) do
          [{_pid, _}] -> {:found_in_process, to}
          [] -> :not_found
        end
    end
  end

  defp build_text_result(:ok, sender, to, message, summary) do
    {:ok,
     ClaudeCode.Tool.ok_result(%{
       "success" => true,
       "message" => "Message queued for delivery to #{to} at its next tool round.",
       "routing" => %{
         "sender" => sender,
         "target" => "@#{to}",
         "summary" => summary,
         "content" => message
       }
     })}
  end

  defp build_text_result({:error, :not_running}, _sender, to, _message, _summary) do
    {:ok,
     ClaudeCode.Tool.ok_result(%{
       "success" => false,
       "message" => "Agent \"#{to}\" is not running"
     })}
  end

  defp build_text_result({:error, :not_found}, _sender, to, _message, _summary) do
    {:ok,
     ClaudeCode.Tool.ok_result(%{
       "success" => false,
       "message" => "Agent \"#{to}\" not found"
     })}
  end

  defp current_agent_name(context) do
    get_in(context, [:options, :agent_name]) || "team-lead"
  end

  defp team_name(context) do
    get_in(context, [:options, :team_name])
  end

  defp generate_request_id(prefix, target) do
    ts = System.system_time(:millisecond)
    rand = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "#{prefix}-#{target}-#{ts}-#{rand}"
  end

  # ── Private: cross-session transport ──────────────────────────────────────

  # Check whether the bridge (Remote Control) connection is active.
  # Mirrors the TypeScript `getReplBridgeHandle() && isReplBridgeActive()` check.
  # In Elixir this is delegated to the optional ClaudeCode.Bridge.Client module.
  defp bridge_connected?(context) do
    # Allow tests / simple sessions to inject bridge status via context.
    case get_in(context, [:options, :bridge_connected]) do
      true -> true
      _ ->
        # Check the optional Bridge.Client module at runtime.
        case Code.ensure_loaded(ClaudeCode.Bridge.Client) do
          {:module, _} -> ClaudeCode.Bridge.Client.connected?()
          {:error, _} -> false
        end
    end
  end

  # Send a message to a Remote Control bridge session.
  # Delegates to ClaudeCode.Bridge.Client if available, otherwise returns
  # {:error, "bridge not available"}.
  defp bridge_send(session_id, message) do
    case Code.ensure_loaded(ClaudeCode.Bridge.Client) do
      {:module, _} ->
        ClaudeCode.Bridge.Client.send_message(session_id, message)

      {:error, _} ->
        {:error, "bridge transport not available in this build"}
    end
  end

  # Send a message to a Unix domain socket endpoint.
  # Delegates to ClaudeCode.Utils.UDSClient if available.
  defp uds_send(socket_path, message) do
    case Code.ensure_loaded(ClaudeCode.Utils.UDSClient) do
      {:module, _} ->
        ClaudeCode.Utils.UDSClient.send(socket_path, message)

      {:error, _} ->
        {:error, "UDS transport not available in this build"}
    end
  end
end
