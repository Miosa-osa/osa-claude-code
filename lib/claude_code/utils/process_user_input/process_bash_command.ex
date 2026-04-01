defmodule ClaudeCode.Utils.ProcessUserInput.ProcessBashCommand do
  @moduledoc """
  Process a raw bash command string into messages for the query pipeline.

  Ported from: src/utils/processUserInput/processBashCommand.tsx

  ## Overview

  When the REPL is in `bash` mode the user input is treated as a shell command
  to execute directly rather than as a natural-language prompt. This module:

    1. Builds a user message from the command string (plus any preceding
       content blocks such as images).
    2. Wraps the command in `<command>` XML tags so the model sees it in the
       structured format the system prompt expects.
    3. Returns `%{messages: [...], should_query: true}` for the standard
       query path.

  The actual shell execution happens in the `BashTool` — this module only
  packages the input for the pipeline.

  ## Message format

  ```
  [UserMessage(content: "<preceding blocks>" + raw_command)]
  [AttachmentMessages from IDE/file context]
  [CommandInputMessage("<command>raw_command</command>")]
  ```

  The `CommandInputMessage` carries the structured command tag so the model
  knows to treat it as a bash execution request.
  """

  require Logger

  alias ClaudeCode.Utils.Messages

  @type content_block :: map()
  @type attachment_message :: map()
  @type process_result :: %{
          messages: [map()],
          should_query: boolean()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Process a bash command string into pipeline messages.

  Arguments:
    * `input`                — the raw bash command string
    * `preceding_blocks`     — content blocks (images, etc.) before the command text
    * `attachment_messages`  — attachment/IDE context messages
    * `context`              — tool use context (used for app state access)
    * `set_tool_jsx`         — callback for setting tool JSX (unused in Elixir)
  """
  @spec process_bash_command(
          String.t(),
          [content_block()],
          [attachment_message()],
          map(),
          any()
        ) :: process_result()
  def process_bash_command(input, preceding_blocks, attachment_messages, _context, _set_tool_jsx) do
    # Build the user message: preceding content blocks + the command text
    user_content =
      case preceding_blocks do
        [] ->
          input

        blocks ->
          blocks ++ [%{type: "text", text: input}]
      end

    user_message = Messages.create_user_message(%{content: user_content})

    # Build the command input message with XML tags
    command_input = Messages.create_command_input_message("<command>#{input}</command>")

    %{
      messages: [user_message | attachment_messages] ++ [command_input],
      should_query: true
    }
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Escape special XML characters in the command to prevent injection
  defp escape_xml(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
