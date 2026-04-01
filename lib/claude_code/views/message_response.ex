defmodule ClaudeCode.Views.MessageResponse do
  @moduledoc """
  Orchestrator that dispatches a raw message map to the correct render function.

  Ported from: `src/components/MessageResponse.js` and the top-level message
  routing logic scattered across the React component tree.

  This is the single entry point that callers should use when they have a
  message map from the conversation history and need a rendered iodata
  representation.

  ## Message shape

  Messages are plain Elixir maps. The dispatch key is `:role` combined with
  content block `:type` (or a `:subtype` for system messages).

  ### Assistant message

      %{role: :assistant, content: [%{type: :text, text: "..."}, ...]}

  ### User message (prompt)

      %{role: :user, content: "text string"}
      %{role: :user, content: [%{type: :text, text: "..."}]}

  ### Tool result (user-role, tool_result content)

      %{role: :user, content: [%{type: :tool_result, tool_use_id: "...", content: "...", is_error: false}]}

  ### System informational message

      %{role: :system, subtype: :text, text: "..."}
      %{role: :system, subtype: :turn_duration, duration_ms: 1234, cost_usd: 0.01}
      %{role: :system, subtype: :memory_saved, file_path: "..."}
      %{role: :system, subtype: :error, error: term(), ...}

  ## Options

  All dispatched render functions accept a common `opts` map:

  - `verbose`         — show full content (default: false)
  - `transcript_mode` — static view, suppress transient progress text (default: false)
  - `add_margin`      — prepend blank line above this block (default: false)

  ## Example

      opts = %{verbose: false, transcript_mode: false, add_margin: true}

      message
      |> MessageResponse.render(opts)
      |> IO.write()
  """

  alias ClaudeCode.Views.Messages
  alias ClaudeCode.Views.Diff

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Render any message map to iodata.

  Dispatches based on `:role` and content type. Returns `[]` (empty iodata)
  for messages that should not produce output (e.g., empty text blocks,
  suppressed thinking blocks, hidden early retries).
  """
  @spec render(map(), map()) :: iodata()
  def render(message, opts \\ %{})

  # ── Assistant messages ──────────────────────────────────────────────────────

  def render(%{role: :assistant, content: content}, opts) when is_list(content) do
    Enum.map(content, &render_assistant_block(&1, opts))
  end

  def render(%{role: :assistant, content: text}, opts) when is_binary(text) do
    Messages.render_assistant_message(%{text: text}, opts)
  end

  # ── User messages ───────────────────────────────────────────────────────────

  # User message with a list of content blocks — may contain tool results
  def render(%{role: :user, content: content}, opts) when is_list(content) do
    Enum.map(content, &render_user_block(&1, opts))
  end

  def render(%{role: :user, content: text}, opts) when is_binary(text) do
    Messages.render_user_message(text, opts)
  end

  # ── System messages ─────────────────────────────────────────────────────────

  def render(%{role: :system} = message, opts) do
    case Map.get(message, :subtype) do
      :error ->
        Messages.render_error(message, opts)

      :api_error ->
        Messages.render_error(message, opts)

      _ ->
        Messages.render_system_message(message, opts)
    end
  end

  # ── Diff messages (virtual role for display) ─────────────────────────────────

  def render(%{role: :diff} = message, _opts) do
    Diff.render_file_diff(message)
  end

  # ── Fallback ─────────────────────────────────────────────────────────────────

  def render(_message, _opts), do: []

  @doc """
  Render a list of messages in sequence.

  Adds `:add_margin` to all messages after the first so there is a blank
  line between consecutive blocks.
  """
  @spec render_all([map()], map()) :: iodata()
  def render_all(messages, opts \\ %{}) when is_list(messages) do
    messages
    |> Enum.with_index()
    |> Enum.map(fn {msg, idx} ->
      block_opts = if idx > 0, do: Map.put(opts, :add_margin, true), else: opts
      render(msg, block_opts)
    end)
  end

  # ── Private helpers ──────────────────────────────────────────────────────────

  defp render_assistant_block(%{type: :text, text: text}, opts) do
    Messages.render_assistant_message(%{text: text}, opts)
  end

  defp render_assistant_block(%{type: "text", text: text}, opts) do
    Messages.render_assistant_message(%{text: text}, opts)
  end

  defp render_assistant_block(%{type: :thinking} = block, opts) do
    Messages.render_thinking(block, opts)
  end

  defp render_assistant_block(%{type: "thinking"} = block, opts) do
    Messages.render_thinking(block, opts)
  end

  defp render_assistant_block(%{type: :redacted_thinking}, _opts) do
    Messages.render_redacted_thinking(%{})
  end

  defp render_assistant_block(%{type: "redacted_thinking"}, _opts) do
    Messages.render_redacted_thinking(%{})
  end

  defp render_assistant_block(%{type: :tool_use} = block, opts) do
    Messages.render_tool_use(block, opts)
  end

  defp render_assistant_block(%{type: "tool_use"} = block, opts) do
    Messages.render_tool_use(block, opts)
  end

  defp render_assistant_block(_block, _opts), do: []

  defp render_user_block(%{type: :tool_result} = block, opts) do
    Messages.render_tool_result(block, opts)
  end

  defp render_user_block(%{type: "tool_result"} = block, opts) do
    Messages.render_tool_result(block, opts)
  end

  defp render_user_block(%{type: :text, text: text}, opts) do
    Messages.render_user_message(text, opts)
  end

  defp render_user_block(%{type: "text", text: text}, opts) do
    Messages.render_user_message(text, opts)
  end

  # Bash output stored as a tagged string inside a text block
  defp render_user_block(%{type: :bash_output, content: content}, opts) do
    Messages.render_bash_output(content, opts)
  end

  defp render_user_block(%{type: "bash_output", content: content}, opts) do
    Messages.render_bash_output(content, opts)
  end

  defp render_user_block(_block, _opts), do: []
end
