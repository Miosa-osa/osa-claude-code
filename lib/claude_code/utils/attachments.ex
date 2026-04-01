defmodule ClaudeCode.Utils.Attachments do
  @moduledoc """
  Attachment processing for multi-modal messages.

  Ported from: src/utils/attachments.ts (3,997 LOC)

  Handles:
    - Processing file attachments into API content blocks
    - Image resizing and compression before API submission
    - Memory / CLAUDE.md injection into system messages
    - Building `ContentBlockParam` lists from mixed attachment types
    - IDE selection injection
    - Plan, task, and todo attachment

  ## Content Block Types

    * `text_block`  — plain text, file contents, memory
    * `image_block` — base64-encoded image (JPEG/PNG/GIF/WebP)
    * `tool_result` — embedded tool result reference

  ## Attachment Types

    * `:file`       — file read from disk (text or image)
    * `:image`      — pasted or dragged image
    * `:memory`     — injected CLAUDE.md memory content
    * `:ide`        — IDE selection (cursor, file, range)
    * `:url`        — fetched URL content
  """

  require Logger

  alias ClaudeCode.Utils.ImageResizer

  # Maximum size for a single text attachment (characters), matches TS source.
  @max_text_attachment_chars 200_000

  # Maximum total tokens for all attachments in one message.
  @max_attachment_tokens 100_000

  # Approximate chars-per-token ratio used for budget estimation.
  @chars_per_token 4

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type media_type :: :png | :jpeg | :gif | :webp

  @type image_source :: %{
          type: :base64,
          media_type: media_type(),
          data: String.t()
        }

  @type text_block :: %{type: :text, text: String.t()}

  @type image_block :: %{
          type: :image,
          source: image_source()
        }

  @type content_block :: text_block() | image_block()

  @type file_attachment :: %{
          required(:type) => :file,
          required(:path) => String.t(),
          optional(:content) => String.t(),
          optional(:mime_type) => String.t()
        }

  @type image_attachment :: %{
          required(:type) => :image,
          required(:data) => String.t(),
          required(:media_type) => media_type(),
          optional(:filename) => String.t()
        }

  @type memory_attachment :: %{
          required(:type) => :memory,
          required(:content) => String.t(),
          optional(:source_path) => String.t()
        }

  @type ide_attachment :: %{
          required(:type) => :ide,
          required(:content) => String.t(),
          optional(:filename) => String.t(),
          optional(:range) => {non_neg_integer(), non_neg_integer()}
        }

  @type attachment ::
          file_attachment()
          | image_attachment()
          | memory_attachment()
          | ide_attachment()

  @type build_result :: %{
          content_blocks: [content_block()],
          token_estimate: non_neg_integer(),
          truncated: boolean()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Build content blocks from a list of attachments.

  Processes each attachment in order, converting it to one or more content
  blocks. Images are resized as needed. Text attachments are truncated if
  they would exceed the per-attachment character limit.

  Returns a map containing:
    * `:content_blocks`  — list of content block maps ready for the API
    * `:token_estimate`  — rough token count for budget tracking
    * `:truncated`       — true if any content was truncated
  """
  @spec build_content_blocks([attachment()]) :: {:ok, build_result()} | {:error, term()}
  def build_content_blocks(attachments) when is_list(attachments) do
    {blocks, total_chars, any_truncated} =
      Enum.reduce(attachments, {[], 0, false}, fn attachment, {acc_blocks, acc_chars, acc_truncated} ->
        case process_attachment(attachment) do
          {:ok, new_blocks, chars} ->
            {acc_blocks ++ new_blocks, acc_chars + chars, acc_truncated}

          {:ok, new_blocks, chars, :truncated} ->
            {acc_blocks ++ new_blocks, acc_chars + chars, true}

          {:error, reason} ->
            Logger.warning("[Attachments] Failed to process attachment: #{inspect(reason)}")
            {acc_blocks, acc_chars, acc_truncated}
        end
      end)

    token_estimate = div(total_chars, @chars_per_token)

    {:ok,
     %{
       content_blocks: blocks,
       token_estimate: token_estimate,
       truncated: any_truncated
     }}
  end

  @doc """
  Process a single file attachment into content blocks.

  For text files: reads up to `@max_text_attachment_chars` characters and
  returns a text block.
  For images: reads the file, resizes via `ImageResizer`, and returns an
  image block.

  Returns `{:ok, blocks, char_count}` or `{:error, reason}`.
  """
  @spec process_file_attachment(String.t()) ::
          {:ok, [content_block()], non_neg_integer()}
          | {:ok, [content_block()], non_neg_integer(), :truncated}
          | {:error, term()}
  def process_file_attachment(path) when is_binary(path) do
    expanded = Path.expand(path)

    case File.stat(expanded) do
      {:error, :enoent} ->
        {:error, {:file_not_found, path}}

      {:error, reason} ->
        {:error, reason}

      {:ok, stat} ->
        if image_extension?(expanded) do
          process_image_file(expanded, stat.size)
        else
          process_text_file(expanded, stat.size)
        end
    end
  end

  @doc """
  Build an image content block from raw base64 data.

  The data should be a base64-encoded string without the data: URI prefix.
  Applies `ImageResizer.maybe_resize/3` if the decoded size exceeds limits.
  """
  @spec build_image_block(String.t(), media_type()) ::
          {:ok, image_block()} | {:error, term()}
  def build_image_block(base64_data, media_type) when is_binary(base64_data) do
    ext = Atom.to_string(media_type)

    case ImageResizer.maybe_resize_base64(base64_data, ext) do
      {:ok, resized_data, final_media_type} ->
        block = %{
          type: :image,
          source: %{
            type: :base64,
            media_type: String.to_existing_atom(final_media_type),
            data: resized_data
          }
        }

        {:ok, block}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Inject memory content (from CLAUDE.md files) into a system prompt.

  Memory files are prefixed with their source path and appended to the
  existing system prompt text.
  """
  @spec inject_memory_into_system_prompt(String.t(), [memory_attachment()]) :: String.t()
  def inject_memory_into_system_prompt(system_prompt, memory_attachments)
      when is_binary(system_prompt) and is_list(memory_attachments) do
    memory_text =
      memory_attachments
      |> Enum.map(&format_memory_block/1)
      |> Enum.join("\n\n")

    if memory_text == "" do
      system_prompt
    else
      system_prompt <> "\n\n" <> memory_text
    end
  end

  @doc """
  Build a text content block with optional truncation.

  If `text` exceeds `max_chars`, it is truncated and a truncation notice
  is appended. The second element of the ok tuple indicates whether
  truncation occurred.
  """
  @spec build_text_block(String.t(), keyword()) ::
          {:ok, text_block(), non_neg_integer(), :ok | :truncated}
  def build_text_block(text, opts \\ []) when is_binary(text) do
    max_chars = Keyword.get(opts, :max_chars, @max_text_attachment_chars)

    {final_text, status} =
      if String.length(text) > max_chars do
        truncated = String.slice(text, 0, max_chars)
        notice = "\n\n[Content truncated at #{max_chars} characters]"
        {truncated <> notice, :truncated}
      else
        {text, :ok}
      end

    block = %{type: :text, text: final_text}
    {:ok, block, String.length(final_text), status}
  end

  @doc """
  Estimate the token count for a list of content blocks.

  Uses a simple character-based heuristic: `total_chars / 4`.
  Image blocks contribute a fixed 1,000 token estimate per image.
  """
  @spec estimate_tokens([content_block()]) :: non_neg_integer()
  def estimate_tokens(content_blocks) when is_list(content_blocks) do
    Enum.reduce(content_blocks, 0, fn block, acc ->
      case block do
        %{type: :text, text: text} ->
          acc + div(String.length(text), @chars_per_token)

        %{type: :image} ->
          # Fixed estimate per image (matches approximate Anthropic pricing)
          acc + 1_000

        _ ->
          acc
      end
    end)
  end

  @doc """
  Check whether the total token estimate for a set of blocks exceeds the budget.
  """
  @spec exceeds_token_budget?([content_block()], non_neg_integer()) :: boolean()
  def exceeds_token_budget?(content_blocks, budget \\ @max_attachment_tokens) do
    estimate_tokens(content_blocks) > budget
  end

  @doc """
  Process an IDE selection attachment into a text content block.

  Formats the selection with file path, optional line range, and content.
  """
  @spec process_ide_selection(ide_attachment()) ::
          {:ok, [content_block()], non_neg_integer()}
  def process_ide_selection(%{type: :ide} = attachment) do
    header =
      case attachment do
        %{filename: filename, range: {start_line, end_line}} ->
          "# #{filename} (lines #{start_line}-#{end_line})\n"

        %{filename: filename} ->
          "# #{filename}\n"

        _ ->
          ""
      end

    content = Map.get(attachment, :content, "")
    text = header <> content

    case build_text_block(text) do
      {:ok, block, chars, _status} -> {:ok, [block], chars}
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec process_attachment(attachment()) ::
          {:ok, [content_block()], non_neg_integer()}
          | {:ok, [content_block()], non_neg_integer(), :truncated}
          | {:error, term()}
  defp process_attachment(%{type: :file, path: path}) do
    process_file_attachment(path)
  end

  defp process_attachment(%{type: :image, data: data, media_type: media_type}) do
    case build_image_block(data, media_type) do
      {:ok, block} ->
        # Estimate chars from base64 size
        chars = div(byte_size(data) * 3, 4)
        {:ok, [block], chars}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp process_attachment(%{type: :memory} = attachment) do
    text = format_memory_block(attachment)

    case build_text_block(text) do
      {:ok, block, chars, :truncated} -> {:ok, [block], chars, :truncated}
      {:ok, block, chars, :ok} -> {:ok, [block], chars}
    end
  end

  defp process_attachment(%{type: :ide} = attachment) do
    process_ide_selection(attachment)
  end

  defp process_attachment(unknown) do
    {:error, {:unknown_attachment_type, Map.get(unknown, :type, :unknown)}}
  end

  @spec process_text_file(String.t(), non_neg_integer()) ::
          {:ok, [content_block()], non_neg_integer()}
          | {:ok, [content_block()], non_neg_integer(), :truncated}
          | {:error, term()}
  defp process_text_file(path, _size) do
    case File.read(path) do
      {:error, reason} ->
        {:error, reason}

      {:ok, content} ->
        header = "# File: #{path}\n\n"
        full_text = header <> content

        case build_text_block(full_text) do
          {:ok, block, chars, :truncated} -> {:ok, [block], chars, :truncated}
          {:ok, block, chars, :ok} -> {:ok, [block], chars}
        end
    end
  end

  @spec process_image_file(String.t(), non_neg_integer()) ::
          {:ok, [content_block()], non_neg_integer()} | {:error, term()}
  defp process_image_file(path, original_size) do
    case File.read(path) do
      {:error, reason} ->
        {:error, reason}

      {:ok, binary} ->
        ext = path |> Path.extname() |> String.trim_leading(".") |> String.downcase()

        case ImageResizer.maybe_resize_binary(binary, original_size, ext) do
          {:ok, resized_binary, media_type} ->
            base64 = Base.encode64(resized_binary)

            block = %{
              type: :image,
              source: %{
                type: :base64,
                media_type: String.to_existing_atom(media_type),
                data: base64
              }
            }

            {:ok, [block], byte_size(resized_binary)}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @spec format_memory_block(memory_attachment()) :: String.t()
  defp format_memory_block(%{content: content} = attachment) do
    header =
      case attachment do
        %{source_path: path} -> "<memory source=\"#{path}\">\n"
        _ -> "<memory>\n"
      end

    header <> content <> "\n</memory>"
  end

  @image_extensions ~w(.jpg .jpeg .png .gif .webp .bmp .tiff .tif .svg .ico)

  @spec image_extension?(String.t()) :: boolean()
  defp image_extension?(path) do
    ext = path |> Path.extname() |> String.downcase()
    ext in @image_extensions
  end
end
