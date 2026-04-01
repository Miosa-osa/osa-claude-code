defmodule ClaudeCode.Utils.ProcessUserInput do
  @moduledoc """
  Main entry point for processing raw user input before it is sent to the
  query engine.

  Ported from: src/utils/processUserInput/processUserInput.ts

  ## Responsibilities

    1. **Immediate display** — for interactive prompt mode, show the input
       immediately while processing continues (via `set_user_input_on_processing`).
    2. **Image processing** — resize/downsample pasted image blocks to stay
       within API limits.
    3. **Attachment extraction** — load file, IDE selection, and agent-mention
       attachments.
    4. **Routing** — dispatch to the correct sub-processor:
       - `/slash commands` → `ProcessSlashCommand`
       - `bash` mode       → `ProcessBashCommand`
       - plain text        → `ProcessTextPrompt`
    5. **Hook execution** — run `UserPromptSubmit` hooks after routing;
       handle blocking, `preventContinuation`, and additional context.
    6. **Image metadata** — append an `isMeta: true` UserMessage with image
       dimensions/paths.

  ## Ultraplan keyword

  When the `ULTRAPLAN` feature flag is on and the user types the ultraplan
  keyword (in interactive prompt mode, not preceded by `/`), the input is
  re-routed to `/ultraplan <rewritten>`.

  ## Bridge origin

  Messages from remote bridge clients (CCR / mobile) have `skip_slash_commands: true`
  to prevent local skills from firing. If the input is a known bridge-safe
  command the flag is cleared.

  ## Return type

  ```elixir
  %{
    messages:        [...],    # messages to add to the conversation
    should_query:    bool,     # whether to send to the model
    allowed_tools:   [...],    # override for allowed tools (slash commands)
    model:           string,   # model override (slash commands)
    effort:          atom,     # effort override (slash commands)
    result_text:     string,   # non-interactive output (forked commands)
    next_input:      string,   # prefill for next input (discover command)
    submit_next_input: bool    # auto-submit next_input
  }
  ```
  """

  require Logger

  alias ClaudeCode.Utils.Attachments
  alias ClaudeCode.Utils.ImageResizer
  alias ClaudeCode.Utils.Messages
  alias ClaudeCode.Utils.ProcessUserInput.ProcessBashCommand
  alias ClaudeCode.Utils.ProcessUserInput.ProcessSlashCommand
  alias ClaudeCode.Utils.ProcessUserInput.ProcessTextPrompt

  @max_hook_output_length 10_000

  @type content_block :: map()
  @type message :: map()
  @type process_result :: %{
          required(:messages) => [message()],
          required(:should_query) => boolean(),
          atom() => term()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Process raw user input, execute hooks, and return pipeline messages.

  ## Options (all optional)

    * `:pre_expansion_input`       — input before `[Pasted text #N]` expansion
    * `:mode`                      — `:prompt` | `:bash` | `:tool`
    * `:pasted_contents`           — map of `id => %{content, media_type, ...}`
    * `:ide_selection`             — IDE text selection context
    * `:messages`                  — existing conversation messages
    * `:set_user_input_on_processing` — callback to display input immediately
    * `:uuid`                      — UUID for the resulting UserMessage
    * `:is_already_processing`     — whether a model turn is in progress
    * `:query_source`              — source tag for analytics
    * `:can_use_tool`              — per-tool permission check fn
    * `:skip_slash_commands`       — treat `/...` as plain text
    * `:bridge_origin`             — relax skip for bridge-safe commands
    * `:is_meta`                   — hide from UI, visible to model
    * `:skip_attachments`          — skip attachment extraction
  """
  @spec process_user_input(
          String.t() | [content_block()],
          map(),
          map()
        ) :: process_result()
  def process_user_input(input, context, opts \\ %{}) do
    mode = Map.get(opts, :mode, :prompt)
    is_meta = Map.get(opts, :is_meta, false)
    set_user_input_on_processing = Map.get(opts, :set_user_input_on_processing)
    uuid = Map.get(opts, :uuid)

    # Immediately display the user input while we process it
    input_string = if is_binary(input), do: input, else: nil

    if mode == :prompt and input_string != nil and not is_meta do
      if is_function(set_user_input_on_processing, 1) do
        set_user_input_on_processing.(input_string)
      end
    end

    result = process_user_input_base(input, context, opts)

    if not result.should_query do
      result
    else
      execute_hooks_and_return(result, input, context, opts)
    end
  end

  # ---------------------------------------------------------------------------
  # Private: base processing (before hooks)
  # ---------------------------------------------------------------------------

  defp process_user_input_base(input, context, opts) do
    mode = Map.get(opts, :mode, :prompt)
    pasted_contents = Map.get(opts, :pasted_contents, %{})
    ide_selection = Map.get(opts, :ide_selection)
    messages = Map.get(opts, :messages, [])
    uuid = Map.get(opts, :uuid)
    is_already_processing = Map.get(opts, :is_already_processing, false)
    query_source = Map.get(opts, :query_source)
    can_use_tool = Map.get(opts, :can_use_tool)
    skip_slash_commands = Map.get(opts, :skip_slash_commands, false)
    bridge_origin = Map.get(opts, :bridge_origin, false)
    is_meta = Map.get(opts, :is_meta, false)
    skip_attachments = Map.get(opts, :skip_attachments, false)
    pre_expansion_input = Map.get(opts, :pre_expansion_input)

    # Collect image metadata texts for isMeta message
    image_metadata_texts = []

    # Process input blocks and extract string + preceding blocks
    {input_string, preceding_blocks, normalized_input, image_metadata_texts} =
      normalize_input(input, image_metadata_texts)

    if input_string == nil and mode != :prompt do
      raise ArgumentError, "Mode #{mode} requires a string input"
    end

    # Extract and convert pasted image content to content blocks
    image_contents =
      pasted_contents
      |> Map.values()
      |> Enum.filter(&valid_image_paste?/1)

    image_paste_ids = Enum.map(image_contents, & &1.id)

    # Process pasted images (resize/downsample)
    {image_content_blocks, image_metadata_texts} =
      process_pasted_images(image_contents, pasted_contents, image_metadata_texts)

    # Bridge-safe slash command override
    effective_skip_slash =
      resolve_effective_skip_slash(bridge_origin, skip_slash_commands, input_string, context)

    case effective_skip_slash do
      {:blocked, msg} ->
        %{
          messages: [
            Messages.create_user_message(%{content: input_string, uuid: uuid}),
            Messages.create_command_input_message(
              "<local-command-stdout>#{msg}</local-command-stdout>"
            )
          ],
          should_query: false,
          result_text: msg
        }

      {:ok, effective_skip} ->
        # Attachment extraction (skip for slash commands — they handle it internally)
        should_extract_attachments =
          not skip_attachments and
            input_string != nil and
            (mode != :prompt or effective_skip or not String.starts_with?(input_string || "", "/"))

        attachment_messages =
          if should_extract_attachments do
            load_attachments(input_string, context, ide_selection, messages, query_source)
          else
            []
          end

        permission_mode = get_in(context, [:app_state, :tool_permission_context, :mode])

        route_input(
          input_string,
          normalized_input,
          preceding_blocks,
          image_content_blocks,
          image_paste_ids,
          attachment_messages,
          mode,
          effective_skip,
          context,
          uuid,
          is_already_processing,
          can_use_tool,
          permission_mode,
          is_meta,
          image_metadata_texts,
          pre_expansion_input
        )
    end
  end

  # ---------------------------------------------------------------------------
  # Private: input normalization
  # ---------------------------------------------------------------------------

  defp normalize_input(input, metadata_texts) when is_binary(input) do
    {input, [], input, metadata_texts}
  end

  defp normalize_input(blocks, metadata_texts) when is_list(blocks) do
    {processed_blocks, new_metadata} =
      Enum.reduce(blocks, {[], metadata_texts}, fn block, {acc, meta} ->
        if block.type == "image" do
          {resized, dims} = maybe_resize_image_block(block)

          new_meta =
            if dims do
              [create_image_metadata_text(dims) | meta]
            else
              meta
            end

          {[resized | acc], new_meta}
        else
          {[block | acc], meta}
        end
      end)

    processed = Enum.reverse(processed_blocks)

    # Extract string from the last text block
    {input_string, preceding} =
      case List.last(processed) do
        %{type: "text", text: text} ->
          {text, Enum.slice(processed, 0, length(processed) - 1)}

        _ ->
          {nil, processed}
      end

    {input_string, preceding, processed, Enum.reverse(new_metadata)}
  end

  defp normalize_input(input, metadata_texts), do: {inspect(input), [], input, metadata_texts}

  # ---------------------------------------------------------------------------
  # Private: routing
  # ---------------------------------------------------------------------------

  defp route_input(
         input_string, normalized_input, preceding_blocks,
         image_content_blocks, image_paste_ids, attachment_messages,
         mode, effective_skip, context, uuid, is_already_processing,
         can_use_tool, permission_mode, is_meta, image_metadata_texts,
         _pre_expansion_input
       ) do
    result =
      cond do
        # Bash mode
        input_string != nil and mode == :bash ->
          ProcessBashCommand.process_bash_command(
            input_string,
            preceding_blocks,
            attachment_messages,
            context,
            nil
          )

        # Slash commands
        input_string != nil and not effective_skip and
            String.starts_with?(input_string, "/") ->
          ProcessSlashCommand.process_slash_command(
            input_string,
            preceding_blocks,
            image_content_blocks,
            attachment_messages,
            context,
            nil,
            uuid,
            is_already_processing,
            can_use_tool
          )

        # Plain text prompt
        true ->
          ProcessTextPrompt.process_text_prompt(
            normalized_input,
            image_content_blocks,
            image_paste_ids,
            attachment_messages,
            uuid,
            permission_mode,
            is_meta
          )
      end

    add_image_metadata_message(result, image_metadata_texts)
  end

  # ---------------------------------------------------------------------------
  # Private: bridge-safe override
  # ---------------------------------------------------------------------------

  defp resolve_effective_skip_slash(false, skip, _input, _context), do: {:ok, skip}
  defp resolve_effective_skip_slash(_bridge, skip, nil, _context), do: {:ok, skip}

  defp resolve_effective_skip_slash(true, _skip, input_string, context) do
    if String.starts_with?(input_string, "/") do
      {cmd_name, _} =
        input_string
        |> String.slice(1, String.length(input_string))
        |> String.split(" ", parts: 2)
        |> case do
          [n | _] -> {n, ""}
          _ -> {"", ""}
        end

      commands = get_in(context, [:options, :commands]) || []

      cmd = Enum.find(commands, fn c ->
        to_string(Map.get(c, :name, "")) == cmd_name
      end)

      if cmd do
        if bridge_safe_command?(cmd) do
          {:ok, false}
        else
          msg = "/#{cmd_name} isn't available over Remote Control."
          {:blocked, msg}
        end
      else
        # Unknown command — fall through to plain text
        {:ok, true}
      end
    else
      {:ok, true}
    end
  end

  defp bridge_safe_command?(cmd) do
    Map.get(cmd, :bridge_safe, false) == true
  end

  # ---------------------------------------------------------------------------
  # Private: image processing
  # ---------------------------------------------------------------------------

  defp process_pasted_images(image_contents, _pasted_contents, metadata_texts) do
    Enum.reduce(image_contents, {[], metadata_texts}, fn img, {blocks, meta} ->
      block = %{
        type: "image",
        source: %{
          type: "base64",
          media_type: img[:media_type] || img["media_type"] || "image/png",
          data: img[:content] || img["content"]
        }
      }

      {resized, dims} = maybe_resize_image_block(block)

      source_path = img[:source_path] || img["source_path"]

      new_meta =
        cond do
          dims ->
            [create_image_metadata_text(dims, source_path) | meta]

          source_path ->
            ["[Image source: #{source_path}]" | meta]

          true ->
            meta
        end

      {[resized | blocks], new_meta}
    end)
    |> then(fn {blocks, meta} ->
      {Enum.reverse(blocks), Enum.reverse(meta)}
    end)
  end

  defp maybe_resize_image_block(block) do
    if Code.ensure_loaded?(ImageResizer) do
      case ImageResizer.maybe_resize_and_downsample_image_block(block) do
        {:ok, resized, dims} -> {resized, dims}
        _ -> {block, nil}
      end
    else
      {block, nil}
    end
  end

  defp create_image_metadata_text(dims, source_path \\ nil) do
    base = "[Image: #{dims.width}x#{dims.height}]"
    if source_path, do: "#{base} (source: #{source_path})", else: base
  end

  defp valid_image_paste?(paste) do
    media_type = paste[:media_type] || paste["media_type"]
    content = paste[:content] || paste["content"]
    is_binary(content) and String.starts_with?(to_string(media_type), "image/")
  end

  # ---------------------------------------------------------------------------
  # Private: attachment loading
  # ---------------------------------------------------------------------------

  defp load_attachments(input_string, context, ide_selection, messages, query_source) do
    if Code.ensure_loaded?(Attachments) do
      case Attachments.get_attachment_messages(
             input_string,
             context,
             ide_selection,
             [],
             messages,
             query_source
           ) do
        {:ok, msgs} -> msgs
        _ -> []
      end
    else
      []
    end
  end

  # ---------------------------------------------------------------------------
  # Private: hook execution
  # ---------------------------------------------------------------------------

  defp execute_hooks_and_return(result, input, context, opts) do
    input_text = if is_binary(input), do: input, else: ""
    permission_mode = get_in(context, [:app_state, :tool_permission_context, :mode])

    hook_results = run_user_prompt_submit_hooks(input_text, permission_mode, context)

    Enum.reduce_while(hook_results, result, fn hook_result, acc ->
      cond do
        hook_result[:blocking_error] ->
          blocking_msg = hook_result.blocking_error
          truncated = truncate_hook_output(blocking_msg)

          {:halt, %{
            messages: [
              Messages.create_system_message(
                "#{truncated}\n\nOriginal prompt: #{input}",
                :warning
              )
            ],
            should_query: false,
            allowed_tools: acc[:allowed_tools]
          }}

        hook_result[:prevent_continuation] ->
          stop_reason = hook_result[:stop_reason]
          msg_text = if stop_reason, do: "Operation stopped by hook: #{stop_reason}", else: "Operation stopped by hook"

          updated_messages = acc.messages ++ [Messages.create_user_message(%{content: msg_text})]
          {:halt, %{acc | messages: updated_messages, should_query: false}}

        hook_result[:additional_contexts] && length(hook_result.additional_contexts) > 0 ->
          attachment = Messages.create_attachment_message(%{
            type: :hook_additional_context,
            content: Enum.map(hook_result.additional_contexts, &truncate_hook_output/1),
            hook_name: "UserPromptSubmit",
            tool_use_id: "hook-#{generate_uuid()}",
            hook_event: "UserPromptSubmit"
          })
          {:cont, %{acc | messages: acc.messages ++ [attachment]}}

        hook_result[:message] ->
          {:cont, %{acc | messages: acc.messages ++ [hook_result.message]}}

        true ->
          {:cont, acc}
      end
    end)
  end

  defp run_user_prompt_submit_hooks(_input, _mode, _context), do: []

  defp add_image_metadata_message(result, []), do: result

  defp add_image_metadata_message(result, texts) do
    meta_msg = Messages.create_user_message(%{
      content: Enum.map(texts, &%{type: "text", text: &1}),
      is_meta: true
    })
    %{result | messages: result.messages ++ [meta_msg]}
  end

  defp truncate_hook_output(content) when is_binary(content) do
    if String.length(content) > @max_hook_output_length do
      String.slice(content, 0, @max_hook_output_length) <>
        "… [output truncated - exceeded #{@max_hook_output_length} characters]"
    else
      content
    end
  end

  defp truncate_hook_output(other), do: inspect(other)

  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4), e::binary-size(12)>> = hex
      "#{a}-#{b}-#{c}-#{d}-#{e}"
    end)
  end
end
