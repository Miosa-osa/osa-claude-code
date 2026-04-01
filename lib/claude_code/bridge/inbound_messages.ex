defmodule ClaudeCode.Bridge.InboundMessages do
  @moduledoc """
  Process an inbound user message from the bridge.

  Ported from: src/bridge/inboundMessages.ts

  Supports both string content and list content (e.g. messages containing
  images). Normalizes image blocks from bridge clients that may use camelCase
  `mediaType` instead of snake_case `media_type` (mobile-apps#5825).

  Returns the extracted fields, or `nil` if the message should be skipped
  (non-user type, missing/empty content).
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @type content :: String.t() | [map()]

  @type extracted :: %{
          content: content(),
          uuid: String.t() | nil
        }

  @doc """
  Extract content and UUID from an inbound SDK message.

  Returns `{:ok, extracted}` or `{:skip, reason}`.
  """
  @spec extract_inbound_message_fields(map()) ::
          {:ok, extracted()} | {:skip, :not_user | :missing_content | :empty_content}
  def extract_inbound_message_fields(%{"type" => "user"} = msg) do
    content = get_in(msg, ["message", "content"])

    cond do
      is_nil(content) ->
        {:skip, :missing_content}

      is_list(content) and content == [] ->
        {:skip, :empty_content}

      true ->
        uuid = if is_binary(msg["uuid"]), do: msg["uuid"], else: nil

        normalized_content =
          if is_list(content) do
            normalize_image_blocks(content)
          else
            content
          end

        {:ok, %{content: normalized_content, uuid: uuid}}
    end
  end

  def extract_inbound_message_fields(_msg), do: {:skip, :not_user}

  @doc """
  Normalize image content blocks from bridge clients.

  iOS/web clients may send `mediaType` (camelCase) instead of `media_type`
  (snake_case), or omit the field entirely. Without normalization, the bad
  block poisons the session — every subsequent API call fails with
  `"media_type: Field required"`.

  Fast-path: returns the original list reference when no normalization is
  needed (zero allocation on the happy path).
  """
  @spec normalize_image_blocks([map()]) :: [map()]
  def normalize_image_blocks(blocks) do
    if Enum.any?(blocks, &malformed_base64_image?/1) do
      Enum.map(blocks, &normalize_block/1)
    else
      blocks
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp malformed_base64_image?(%{"type" => "image", "source" => %{"type" => "base64"} = src}) do
    not is_binary(src["media_type"])
  end

  defp malformed_base64_image?(_), do: false

  defp normalize_block(%{"type" => "image", "source" => %{"type" => "base64"} = src} = block) do
    if is_binary(src["media_type"]) do
      # Already correct
      block
    else
      media_type =
        cond do
          is_binary(src["mediaType"]) and src["mediaType"] != "" ->
            src["mediaType"]

          true ->
            detect_image_format_from_base64(src["data"])
        end

      %{
        block
        | "source" => %{
            "type" => "base64",
            "media_type" => media_type,
            "data" => src["data"]
          }
      }
    end
  end

  defp normalize_block(block), do: block

  # Detect image format from a base64-encoded string.
  # Decodes the first few bytes and checks the magic number.
  defp detect_image_format_from_base64(nil), do: "image/jpeg"

  defp detect_image_format_from_base64(data) when is_binary(data) do
    # Take a small prefix — enough for magic number detection
    prefix = String.slice(data, 0, 16)

    case Base.decode64(prefix, padding: false) do
      {:ok, <<0xFF, 0xD8, _::binary>>} -> "image/jpeg"
      {:ok, <<0x89, 0x50, 0x4E, 0x47, _::binary>>} -> "image/png"
      {:ok, <<0x47, 0x49, 0x46, _::binary>>} -> "image/gif"
      {:ok, <<0x52, 0x49, 0x46, 0x46, _, _, _, _, 0x57, 0x45, 0x42, 0x50, _::binary>>} -> "image/webp"
      _ -> "image/jpeg"
    end
  rescue
    _ -> "image/jpeg"
  end
end
