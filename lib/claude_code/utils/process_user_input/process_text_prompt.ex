defmodule ClaudeCode.Utils.ProcessUserInput.ProcessTextPrompt do
  @moduledoc """
  Process a plain-text (or mixed content-block) prompt into a `UserMessage`.

  Ported from: src/utils/processUserInput/processTextPrompt.ts

  ## Responsibilities

    1. Generate a `prompt_id` UUID and set it as the current prompt context.
    2. Emit a `user_prompt` OTel event.
    3. Log `is_negative` and `is_keep_going` keyword analytics.
    4. Build a `UserMessage` that includes:
       - The text (or content block array)
       - Any pasted image content blocks (appended after the text)
       - Any attachment messages
    5. Return `%{messages: [...], should_query: true}`.

  ## Input shapes

  `input` may be:
    * A plain `String.t()` — the user typed text
    * A list of `content_block()` — mixed content (text + images) from the SDK
      or VS Code extension

  When pasted images are present (`image_content_blocks` is non-empty), a
  combined content array is built: text first, then images below.
  """

  require Logger

  alias ClaudeCode.Types.Message
  alias ClaudeCode.Utils.Messages

  @type content_block :: %{type: String.t(), text: String.t()} | %{type: String.t()}
  @type attachment_message :: map()
  @type permission_mode :: :default | :acceptEdits | :bypassPermissions | :plan
  @type process_result :: %{
          messages: [map()],
          should_query: boolean()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Convert raw user input into a `UserMessage` (plus any attachment messages).

  Returns `%{messages: [...], should_query: true}`.
  """
  @spec process_text_prompt(
          String.t() | [content_block()],
          [content_block()],
          [integer()],
          [attachment_message()],
          String.t() | nil,
          permission_mode() | nil,
          boolean() | nil
        ) :: process_result()
  def process_text_prompt(
        input,
        image_content_blocks,
        image_paste_ids,
        attachment_messages,
        uuid \\ nil,
        permission_mode \\ nil,
        is_meta \\ nil
      ) do
    prompt_id = generate_uuid()
    set_prompt_id(prompt_id)

    # Extract the user-facing prompt text for analytics
    user_prompt_text = extract_first_text(input)

    # For OTel, use the LAST text block so VS Code input (which prepends
    # context blocks before the actual prompt) reports the real prompt.
    otel_prompt_text = extract_last_text(input)

    # Emit OTel event
    if otel_prompt_text != "" do
      emit_otel_event("user_prompt", %{
        "prompt_length" => String.length(otel_prompt_text),
        "prompt" => otel_prompt_text,
        "prompt.id" => prompt_id
      })
    end

    # Analytics: negative and keep-going keywords
    is_negative = matches_negative_keyword?(user_prompt_text)
    is_keep_going = matches_keep_going_keyword?(user_prompt_text)

    Logger.debug("[ProcessTextPrompt] is_negative=#{is_negative} is_keep_going=#{is_keep_going}")

    # Build the UserMessage
    user_message =
      if Enum.empty?(image_content_blocks) do
        # No pasted images — simple message
        Messages.create_user_message(%{
          content: input,
          uuid: uuid,
          permission_mode: permission_mode,
          is_meta: is_meta || nil
        })
      else
        # Has pasted images — build combined content: text first, then images
        text_content =
          case input do
            text when is_binary(text) ->
              if String.trim(text) != "" do
                [%{type: "text", text: text}]
              else
                []
              end

            blocks when is_list(blocks) ->
              blocks
          end

        Messages.create_user_message(%{
          content: text_content ++ image_content_blocks,
          uuid: uuid,
          image_paste_ids: if(Enum.empty?(image_paste_ids), do: nil, else: image_paste_ids),
          permission_mode: permission_mode,
          is_meta: is_meta || nil
        })
      end

    %{
      messages: [user_message | attachment_messages],
      should_query: true
    }
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp extract_first_text(input) when is_binary(input), do: input

  defp extract_first_text(blocks) when is_list(blocks) do
    Enum.find_value(blocks, "", fn
      %{type: "text", text: text} -> text
      %{"type" => "text", "text" => text} -> text
      _ -> nil
    end)
  end

  defp extract_last_text(input) when is_binary(input), do: input

  defp extract_last_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.filter(fn
      %{type: "text"} -> true
      %{"type" => "text"} -> true
      _ -> false
    end)
    |> List.last()
    |> case do
      nil -> ""
      %{text: t} -> t
      %{"text" => t} -> t
    end
  end

  defp matches_negative_keyword?(text) do
    # Mirror of userPromptKeywords.matchesNegativeKeyword
    text_lower = String.downcase(text)
    Enum.any?(["stop", "cancel", "abort", "exit", "quit", "no", "nevermind"],
      &String.contains?(text_lower, &1))
  end

  defp matches_keep_going_keyword?(text) do
    # Mirror of userPromptKeywords.matchesKeepGoingKeyword
    text_lower = String.downcase(text)
    Enum.any?(["continue", "keep going", "go on", "proceed", "yes", "ok"],
      &String.contains?(text_lower, &1))
  end

  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4), e::binary-size(12)>> = hex
      "#{a}-#{b}-#{c}-#{d}-#{e}"
    end)
  end

  defp set_prompt_id(id) do
    # Store in process dictionary for downstream access
    Process.put(:current_prompt_id, id)
  end

  defp emit_otel_event(name, attrs) do
    # Delegate to the telemetry module when available
    if Code.ensure_loaded?(ClaudeCode.Utils.Telemetry) do
      ClaudeCode.Utils.Telemetry.log_event(name, attrs)
    else
      Logger.debug("[OTel] #{name}: #{inspect(attrs)}")
    end
  end
end
