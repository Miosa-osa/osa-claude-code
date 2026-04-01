defmodule ClaudeCode.Remote.PermissionBridge do
  import Bitwise
  @moduledoc """
  Remote permission bridge — handles `can_use_tool` control requests from CCR.

  In remote (CCR) mode, the tool runs on the CCR container, not locally.
  When the model calls a tool, CCR sends a `control_request` with subtype
  `can_use_tool` over the WebSocket. The local client must:

  1. Present an approval UI to the user
  2. Send a `control_response` back over the WebSocket with `behavior: allow | deny`

  This module constructs the synthetic `AssistantMessage` and `Tool` stub that
  the permission UI components need to render the approval dialog, even though
  the actual tool use is happening remotely.

  ## Synthetic assistant message

  The ToolUseConfirm component requires a real `AssistantMessage` with the tool
  use block inside. In remote mode we don't have one — the assistant turn is
  running on CCR. We build a minimal synthetic message using the tool name,
  input, and tool_use_id from the permission request.

  ## Tool stub

  If the remote CCR has MCP tools or tools the local CLI doesn't know about,
  we create a minimal stub so the permission dialog renders something sensible
  instead of crashing on a nil tool reference.
  """

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type permission_request :: %{
          tool_name: String.t(),
          tool_use_id: String.t(),
          input: map(),
          description: String.t() | nil
        }

  @type permission_response ::
          {:allow, updated_input :: map()}
          | {:deny, message :: String.t()}

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Build a synthetic assistant message for a remote permission request.

  The permission UI requires an `AssistantMessage`-shaped map containing the
  tool use block. In remote mode we synthesize one from the control request
  fields.
  """
  @spec synthetic_assistant_message(permission_request(), String.t()) :: map()
  def synthetic_assistant_message(request, request_id) do
    tool_use_id = request["tool_use_id"]
    tool_name = request["tool_name"]
    input = request["input"] || %{}

    %{
      type: :assistant,
      uuid: generate_uuid(),
      message: %{
        "id" => "remote-#{request_id}",
        "type" => "message",
        "role" => "assistant",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => tool_use_id,
            "name" => tool_name,
            "input" => input
          }
        ],
        "model" => "",
        "stop_reason" => nil,
        "stop_sequence" => nil,
        "usage" => %{
          "input_tokens" => 0,
          "output_tokens" => 0,
          "cache_creation_input_tokens" => 0,
          "cache_read_input_tokens" => 0
        }
      },
      request_id: nil,
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  @doc """
  Build a minimal tool stub for tools not registered locally.

  When the remote CCR runs an MCP tool or any tool the local CLI doesn't know
  about, this stub provides the permission dialog with enough information to
  render the approval prompt.
  """
  @spec tool_stub(String.t()) :: map()
  def tool_stub(tool_name) do
    %{
      name: tool_name,
      user_facing_name: tool_name,
      description: "Remote tool: #{tool_name}",
      is_read_only: false,
      needs_permissions: true,
      is_mcp: false,
      input_schema: %{},
      render_tool_use_message: fn input ->
        entries = Map.to_list(input)

        if entries == [] do
          ""
        else
          entries
          |> Enum.take(3)
          |> Enum.map(fn {k, v} ->
            v_str = if is_binary(v), do: v, else: Jason.encode!(v)
            "#{k}: #{v_str}"
          end)
          |> Enum.join(", ")
        end
      end
    }
  end

  @doc """
  Format a permission response for sending back over the WebSocket.

  Returns the `control_response` map ready for `WebSocket.send_control_response/2`.
  """
  @spec format_response(String.t(), permission_response()) :: map()
  def format_response(request_id, {:allow, updated_input}) do
    %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "success",
        "request_id" => request_id,
        "response" => %{
          "behavior" => "allow",
          "updatedInput" => updated_input
        }
      }
    }
  end

  def format_response(request_id, {:deny, message}) do
    %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "success",
        "request_id" => request_id,
        "response" => %{
          "behavior" => "deny",
          "message" => message
        }
      }
    }
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp generate_uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    :io_lib.format(
      "~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
      [a, b, band(c, 0x0FFF), bor(band(d, 0x3FFF), 0x8000), e]
    )
    |> IO.iodata_to_binary()
  end
end
