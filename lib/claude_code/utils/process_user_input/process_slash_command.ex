defmodule ClaudeCode.Utils.ProcessUserInput.ProcessSlashCommand do
  @moduledoc """
  Execute a slash command and return the resulting messages.

  Ported from: src/utils/processUserInput/processSlashCommand.tsx

  ## Overview

  Slash commands (`/commit`, `/help`, `/init`, etc.) take several forms:

    * **Local JSX** — renders a React component in the terminal (skipped in
      Elixir; output is produced by the CLI renderer).
    * **Prompt** — runs in a sub-agent via `runAgent` with the command's
      skill content as the system prompt.
    * **Forked** — spawned as a background sub-agent (Kairos / assistant mode).

  This module handles the `processSlashCommand` entry point:

    1. Parse the slash command name and args.
    2. Find the command in the registry.
    3. Dispatch to the appropriate handler.
    4. Return `%{messages: [...], should_query: bool, command: cmd}`.

  ## Message format (prompt commands)

  ```
  [UserMessage(content: slash_command_text)]
  [SystemMessage(content: skill_content)]
  ```

  The model sees both the raw slash command (for context) and the skill's
  system prompt expansion.

  ## Unknown / unrecognised commands

  Returns a `SystemMessage` with an "Unknown skill" error and
  `should_query: false`.
  """

  require Logger

  alias ClaudeCode.Commands
  alias ClaudeCode.Utils.Messages

  @type content_block :: map()
  @type attachment_message :: map()
  @type process_result :: %{
          messages: [map()],
          should_query: boolean(),
          command: map() | nil,
          allowed_tools: [String.t()] | nil,
          model: String.t() | nil,
          effort: atom() | nil
        }

  # Max characters a hook output may contribute before truncation
  @max_hook_output_length 10_000

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Execute a slash command and return the resulting pipeline messages.

  Arguments:
    * `input`                — the full slash command string including `/`
    * `preceding_blocks`     — content blocks before the command text
    * `image_content_blocks` — pasted images to include in the user message
    * `attachment_messages`  — attachment/IDE context messages
    * `context`              — tool use context (app state, commands registry, etc.)
    * `set_tool_jsx`         — callback for setting tool JSX (CLI: no-op)
    * `uuid`                 — optional UUID for the resulting UserMessage
    * `is_already_processing`— whether a turn is already in progress
    * `can_use_tool`         — per-tool permission check function
  """
  @spec process_slash_command(
          String.t(),
          [content_block()],
          [content_block()],
          [attachment_message()],
          map(),
          any(),
          String.t() | nil,
          boolean() | nil,
          function() | nil
        ) :: process_result()
  def process_slash_command(
        input,
        preceding_blocks,
        image_content_blocks,
        attachment_messages,
        context,
        _set_tool_jsx,
        uuid \\ nil,
        is_already_processing \\ false,
        _can_use_tool \\ nil
      ) do
    case parse_slash_command(input) do
      nil ->
        unknown_command_result(input, uuid)

      {command_name, args} ->
        case find_command(command_name, context) do
          nil ->
            unknown_command_result(input, uuid)

          command ->
            dispatch_command(
              command,
              command_name,
              args,
              input,
              preceding_blocks,
              image_content_blocks,
              attachment_messages,
              context,
              uuid,
              is_already_processing
            )
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: command dispatch
  # ---------------------------------------------------------------------------

  defp dispatch_command(command, command_name, args, input, preceding_blocks,
                        image_content_blocks, attachment_messages, context,
                        uuid, is_already_processing) do
    Logger.debug("[ProcessSlashCommand] executing /#{command_name}")

    case Map.get(command, :type, :prompt) do
      :local ->
        handle_local_command(command, command_name, args, input, uuid)

      :prompt ->
        handle_prompt_command(command, args, input, preceding_blocks,
                             image_content_blocks, attachment_messages, context, uuid)

      :forked ->
        handle_forked_command(command, args, input, preceding_blocks,
                             image_content_blocks, attachment_messages, context, uuid)

      _ ->
        handle_prompt_command(command, args, input, preceding_blocks,
                             image_content_blocks, attachment_messages, context, uuid)
    end
  end

  # Local commands produce output immediately and do not query the model
  defp handle_local_command(command, command_name, args, input, uuid) do
    user_msg = Messages.create_user_message(%{content: input, uuid: uuid})

    result =
      try do
        run_fn = Map.get(command, :run)

        if is_function(run_fn) do
          run_fn.(args)
        else
          {:error, "command #{command_name} has no run function"}
        end
      rescue
        e ->
          Logger.error("[ProcessSlashCommand] local command failed: #{Exception.message(e)}")
          {:error, Exception.message(e)}
      end

    output =
      case result do
        {:ok, text} when is_binary(text) -> text
        text when is_binary(text) -> text
        _ -> ""
      end

    cmd_msg =
      if output != "" do
        [Messages.create_command_input_message(
          "<local-command-stdout>#{output}</local-command-stdout>"
        )]
      else
        []
      end

    %{
      messages: [user_msg] ++ cmd_msg,
      should_query: false,
      command: command,
      allowed_tools: nil,
      model: nil,
      effort: nil,
      result_text: output
    }
  end

  # Prompt commands expand the skill content into a system message
  defp handle_prompt_command(command, args, input, preceding_blocks,
                             image_content_blocks, attachment_messages, context, uuid) do
    skill_content = expand_skill_content(command, args, context)

    # Build user message: preceding blocks + pasted images + the slash command text
    user_content = build_user_content(preceding_blocks, image_content_blocks, input)
    user_msg = Messages.create_user_message(%{content: user_content, uuid: uuid})

    messages =
      if skill_content do
        [user_msg | attachment_messages] ++
          [Messages.create_system_message(skill_content)]
      else
        [user_msg | attachment_messages]
      end

    %{
      messages: messages,
      should_query: true,
      command: command,
      allowed_tools: Map.get(command, :allowed_tools),
      model: Map.get(command, :model),
      effort: Map.get(command, :effort)
    }
  end

  # Forked commands run in a background sub-agent
  defp handle_forked_command(command, args, input, preceding_blocks,
                             image_content_blocks, attachment_messages, context, uuid) do
    # For forked commands we build the user message and hand off to the agent runner
    user_content = build_user_content(preceding_blocks, image_content_blocks, input)
    user_msg = Messages.create_user_message(%{content: user_content, uuid: uuid})

    # Spawn the sub-agent asynchronously
    agent_name = Map.get(command, :name, "unknown")
    Logger.debug("[ProcessSlashCommand] forking sub-agent for /#{agent_name}")

    Task.start(fn ->
      run_forked_command(command, args, context)
    end)

    %{
      messages: [user_msg | attachment_messages],
      should_query: false,
      command: command,
      allowed_tools: nil,
      model: nil,
      effort: nil
    }
  end

  defp run_forked_command(command, args, context) do
    try do
      runner = Map.get(command, :forked_runner)

      if is_function(runner) do
        runner.(args, context)
      end
    rescue
      e ->
        Logger.error("[ProcessSlashCommand] forked command failed: #{Exception.message(e)}")
    end
  end

  # ---------------------------------------------------------------------------
  # Private: helpers
  # ---------------------------------------------------------------------------

  defp parse_slash_command(input) do
    # Strip the leading `/`, split into command name and args
    without_slash = String.slice(input, 1, String.length(input))

    case String.split(without_slash, " ", parts: 2) do
      [name | _] when name == "" -> nil
      [name] -> {name, ""}
      [name, args] -> {name, args}
    end
  end

  defp find_command(command_name, context) do
    commands = get_in(context, [:options, :commands]) || []

    Enum.find(commands, fn cmd ->
      cmd_name = Map.get(cmd, :name, "") |> to_string()
      cmd_name == command_name
    end)
  end

  defp expand_skill_content(command, _args, _context) do
    Map.get(command, :prompt) || Map.get(command, :system_prompt)
  end

  defp build_user_content([], [], text), do: text

  defp build_user_content(preceding, images, text) do
    text_block = %{type: "text", text: text}
    preceding ++ images ++ [text_block]
  end

  defp unknown_command_result(input, uuid) do
    command_name =
      case String.split(input, " ", parts: 2) do
        [name | _] -> String.slice(name, 1, String.length(name))
        _ -> input
      end

    user_msg = Messages.create_user_message(%{content: input, uuid: uuid})

    error_msg =
      Messages.create_command_input_message(
        "<local-command-stdout>Unknown skill: /#{command_name}</local-command-stdout>"
      )

    %{
      messages: [user_msg, error_msg],
      should_query: false,
      command: nil,
      allowed_tools: nil,
      model: nil,
      effort: nil
    }
  end

  defp _truncate(content) do
    if String.length(content) > @max_hook_output_length do
      String.slice(content, 0, @max_hook_output_length) <>
        "… [output truncated - exceeded #{@max_hook_output_length} characters]"
    else
      content
    end
  end
end
