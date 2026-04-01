defmodule ClaudeCode.Types do
  @moduledoc """
  Core type definitions for ClaudeCode.

  Ported from: src/Tool.ts, src/types/, src/utils/messages.ts
  """

  # ── Message Types ──────────────────────────────────────────────────────

  @type role :: :user | :assistant | :system

  @type content_block ::
          text_block()
          | tool_use_block()
          | tool_result_block()
          | image_block()
          | thinking_block()

  @type text_block :: %{type: :text, text: String.t()}

  @type tool_use_block :: %{
          type: :tool_use,
          id: String.t(),
          name: String.t(),
          input: map()
        }

  @type tool_result_block :: %{
          type: :tool_result,
          tool_use_id: String.t(),
          content: String.t() | [content_block()],
          is_error: boolean()
        }

  @type image_block :: %{
          type: :image,
          source: %{type: :base64, media_type: String.t(), data: String.t()}
        }

  @type thinking_block :: %{
          type: :thinking,
          thinking: String.t()
        }

  @type message :: %{
          role: role(),
          content: String.t() | [content_block()]
        }

  # ── Tool Types ─────────────────────────────────────────────────────────

  @type tool_definition :: %{
          name: String.t(),
          description: String.t(),
          input_schema: map()
        }

  @type tool_result :: %{
          content: String.t() | [content_block()],
          is_error: boolean()
        }

  @type permission_result ::
          :allow
          | :deny
          | {:ask, String.t()}

  @type permission_mode ::
          :prompt
          | :allow_all
          | :deny_all
          | :plan_mode

  # ── Session Types ──────────────────────────────────────────────────────

  @type session_id :: String.t()
  @type agent_id :: String.t()
  @type tool_use_id :: String.t()

  @type session_config :: %{
          model: String.t(),
          max_tokens: pos_integer(),
          system_prompt: String.t(),
          tools: [tool_definition()],
          permission_mode: permission_mode(),
          working_directory: String.t()
        }

  # ── API Types ──────────────────────────────────────────────────────────

  @type api_request :: %{
          model: String.t(),
          max_tokens: pos_integer(),
          messages: [message()],
          system: String.t() | [map()],
          tools: [tool_definition()],
          stream: boolean(),
          metadata: map()
        }

  @type api_response :: %{
          id: String.t(),
          type: :message,
          role: :assistant,
          content: [content_block()],
          model: String.t(),
          stop_reason: :end_turn | :tool_use | :max_tokens | :stop_sequence,
          usage: usage()
        }

  @type usage :: %{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_creation_input_tokens: non_neg_integer(),
          cache_read_input_tokens: non_neg_integer()
        }

  # ── MCP Types ──────────────────────────────────────────────────────────

  @type mcp_server_config :: %{
          command: String.t(),
          args: [String.t()],
          env: map(),
          type: :stdio | :sse
        }

  @type mcp_tool :: %{
          server_name: String.t(),
          name: String.t(),
          description: String.t(),
          input_schema: map()
        }

  # ── Cost Types ─────────────────────────────────────────────────────────

  @type cost_entry :: %{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer(),
          model: String.t(),
          timestamp: DateTime.t()
        }
end
