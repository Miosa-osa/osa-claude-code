defmodule ClaudeCode.Utils.ImageResizer do
  @moduledoc """
  Image processing: resize and compress images for API submission.

  Ported from: src/utils/imageResizer.ts

  ## Overview

  The Anthropic Messages API imposes size and dimension limits on images:

    * Maximum dimension: 8000×8000 pixels
    * Target raw byte size: 5,242,880 bytes (≈5 MB)
    * Maximum base64 size: 8,388,608 bytes (≈8 MB, 6MB decoded)

  This module resizes and/or compresses images to meet these constraints.

  ## Strategy (mirrors TypeScript source)

    1. If the image is within all limits, return it unchanged.
    2. If dimensions are OK but the file is too large, try format-appropriate
       compression (PNG palette, then JPEG at decreasing quality).
    3. If dimensions need reduction, resize to fit within the bounding box while
       preserving aspect ratio, then apply compression.
    4. Last resort: hard-resize to 1000-wide and JPEG at quality 20.

  ## Backend

  Image processing is performed via the `Image` library (wraps `libvips`).
  When `Image` is not available (e.g. in a stripped release) the module falls
  back to returning the original buffer unchanged if it fits within the base64
  API limit, or raises `ImageResizeError` otherwise.

  ## Format Detection

  Media type is determined from the first 12 magic bytes of the buffer rather
  than trusting the file extension, so renamed or misidentified files are
  handled correctly.
  """

  require Logger

  @image_max_width 8000
  @image_max_height 8000
  # 5 MB
  @image_target_raw_size 5 * 1024 * 1024
  # ~8 MB base64
  @api_image_max_base64_size 8 * 1024 * 1024
  @jpeg_quality_steps [80, 60, 40, 20]
  @smaller_fallback_width 1000

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type media_type_string :: String.t()

  @type image_dimensions :: %{
          original_width: non_neg_integer() | nil,
          original_height: non_neg_integer() | nil,
          display_width: non_neg_integer() | nil,
          display_height: non_neg_integer() | nil
        }

  @type resize_result :: %{
          buffer: binary(),
          media_type: media_type_string(),
          dimensions: image_dimensions() | nil
        }

  @type compressed_image_result :: %{
          base64: String.t(),
          media_type: media_type_string(),
          original_size: non_neg_integer()
        }

  defmodule ImageResizeError do
    @moduledoc "Raised when image resizing fails and the image exceeds the API limit."
    defexception [:message]
  end

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Resize an image buffer to meet the API's size and dimension constraints.

  `binary` is the raw image bytes.
  `original_size` is `byte_size(binary)` (passed separately so callers can
  cache the stat).
  `ext` is the file extension (e.g. `"png"`, `"jpeg"`, `"jpg"`, `"webp"`).

  Returns `{:ok, resized_binary, media_type}` on success or `{:error, reason}`
  on failure.

  Raises `ImageResizeError` only when the image is too large AND compression
  failed — letting it propagate to the caller for user-facing error handling.
  """
  @spec maybe_resize_binary(binary(), non_neg_integer(), String.t()) ::
          {:ok, binary(), media_type_string()} | {:error, term()}
  def maybe_resize_binary(binary, original_size, ext)
      when is_binary(binary) and is_integer(original_size) and is_binary(ext) do
    if byte_size(binary) == 0 do
      {:error, :empty_image}
    else
      media_type = detect_format_from_buffer(binary) || normalize_ext(ext)

      case do_resize(binary, original_size, media_type) do
        {:ok, result} -> {:ok, result.buffer, result.media_type}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Resize an image given as a base64-encoded string.

  Returns `{:ok, resized_base64, media_type}` or `{:error, reason}`.
  """
  @spec maybe_resize_base64(String.t(), String.t()) ::
          {:ok, String.t(), media_type_string()} | {:error, term()}
  def maybe_resize_base64(base64_data, ext) when is_binary(base64_data) and is_binary(ext) do
    try do
      binary = Base.decode64!(base64_data)
      original_size = byte_size(binary)

      case maybe_resize_binary(binary, original_size, ext) do
        {:ok, resized_binary, media_type} ->
          {:ok, Base.encode64(resized_binary), media_type}

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      e -> {:error, {:base64_decode_failed, Exception.message(e)}}
    end
  end

  @doc """
  Compress an image buffer to fit within `max_bytes`.

  Uses a multi-strategy approach:
    1. Progressive resizing at scale factors 1.0, 0.75, 0.5, 0.25
    2. Palette PNG optimization (PNG only)
    3. JPEG conversion at moderate quality
    4. Ultra-compressed JPEG at quality 20, 400×400

  Returns `{:ok, compressed_result}` or `{:error, reason}`.
  """
  @spec compress_image_buffer(binary(), non_neg_integer(), String.t() | nil) ::
          {:ok, compressed_image_result()} | {:error, term()}
  def compress_image_buffer(binary, max_bytes \\ @image_target_raw_size, original_media_type \\ nil)
      when is_binary(binary) do
    if byte_size(binary) <= max_bytes do
      media_type = original_media_type || detect_format_from_buffer(binary) || "image/png"
      {:ok, %{base64: Base.encode64(binary), media_type: media_type, original_size: byte_size(binary)}}
    else
      do_compress(binary, max_bytes, original_media_type)
    end
  end

  @doc """
  Detect the image media type from magic bytes.

  Returns a media type string (`"image/png"`, `"image/jpeg"`, etc.) or `nil`
  when the format is unrecognised.
  """
  @spec detect_format_from_buffer(binary()) :: media_type_string() | nil
  def detect_format_from_buffer(<<0x89, 0x50, 0x4E, 0x47, _::binary>>), do: "image/png"
  def detect_format_from_buffer(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  def detect_format_from_buffer(<<0x47, 0x49, 0x46, _::binary>>), do: "image/gif"

  def detect_format_from_buffer(<<0x52, 0x49, 0x46, 0x46, _::32, 0x57, 0x45, 0x42, 0x50, _::binary>>) do
    "image/webp"
  end

  def detect_format_from_buffer(_), do: nil

  @doc """
  Create an informational text description of image dimensions and source path.

  Returns `nil` when there is no useful metadata to report.
  """
  @spec create_image_metadata_text(image_dimensions(), String.t() | nil) :: String.t() | nil
  def create_image_metadata_text(dims, source_path \\ nil) do
    %{
      original_width: ow,
      original_height: oh,
      display_width: dw,
      display_height: dh
    } = dims

    has_valid_dims = ow && oh && dw && dh && dw > 0 && dh > 0

    if not has_valid_dims do
      if source_path, do: "[Image source: #{source_path}]", else: nil
    else
      was_resized = ow != dw or oh != dh

      if not was_resized and is_nil(source_path) do
        nil
      else
        parts = []

        parts = if source_path, do: ["source: #{source_path}" | parts], else: parts

        parts =
          if was_resized do
            scale = ow / dw
            [
              "original #{ow}x#{oh}, displayed at #{dw}x#{dh}. Multiply coordinates by #{Float.round(scale, 2)} to map to original image."
              | parts
            ]
          else
            parts
          end

        if parts == [] do
          nil
        else
          "[Image: #{Enum.join(Enum.reverse(parts), ", ")}]"
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private — core resize logic
  # ---------------------------------------------------------------------------

  @spec do_resize(binary(), non_neg_integer(), media_type_string()) ::
          {:ok, resize_result()} | {:error, term()}
  defp do_resize(binary, original_size, media_type) do
    # Try to use the Image library if available; otherwise fall back to
    # size-only checking with no actual resize.
    if image_library_available?() do
      resize_with_image_lib(binary, original_size, media_type)
    else
      fallback_resize(binary, original_size, media_type)
    end
  end

  @spec resize_with_image_lib(binary(), non_neg_integer(), media_type_string()) ::
          {:ok, resize_result()} | {:error, term()}
  defp resize_with_image_lib(binary, original_size, media_type) do
    try do
      image_mod = get_image_module()

      {:ok, img} = image_mod.from_binary(binary)
      {:ok, %{width: orig_w, height: orig_h}} = image_mod.shape(img)

      needs_dim_resize = orig_w > @image_max_width or orig_h > @image_max_height

      # If within all limits, return unchanged
      if original_size <= @image_target_raw_size and not needs_dim_resize do
        dims = %{
          original_width: orig_w,
          original_height: orig_h,
          display_width: orig_w,
          display_height: orig_h
        }

        {:ok, %{buffer: binary, media_type: media_type, dimensions: dims}}
      else
        # Compute target dimensions
        {target_w, target_h} = compute_target_dimensions(orig_w, orig_h)

        # Resize if needed
        {resized_binary, final_w, final_h} =
          if needs_dim_resize do
            {:ok, resized} =
              image_mod.thumbnail(img, target_w, resize: :down, fit: :inside)

            {:ok, out} = image_mod.to_binary(resized, suffix: ".png")
            {:ok, %{width: fw, height: fh}} = image_mod.shape(resized)
            {out, fw, fh}
          else
            {binary, orig_w, orig_h}
          end

        # Apply compression if still too large
        final_binary =
          if byte_size(resized_binary) > @image_target_raw_size do
            compress_to_fit(resized_binary, image_mod, media_type) || resized_binary
          else
            resized_binary
          end

        dims = %{
          original_width: orig_w,
          original_height: orig_h,
          display_width: final_w,
          display_height: final_h
        }

        {:ok, %{buffer: final_binary, media_type: determine_final_media_type(final_binary, media_type), dimensions: dims}}
      end
    rescue
      e ->
        Logger.warning("[ImageResizer] Image library processing failed: #{Exception.message(e)}")
        fallback_resize(binary, original_size, media_type)
    end
  end

  @spec fallback_resize(binary(), non_neg_integer(), media_type_string()) ::
          {:ok, resize_result()} | {:error, term()}
  defp fallback_resize(binary, original_size, media_type) do
    # No image library — only check base64 size limit
    base64_size = ceil(original_size * 4 / 3)

    if base64_size <= @api_image_max_base64_size do
      {:ok, %{buffer: binary, media_type: media_type, dimensions: nil}}
    else
      {:error,
       %ImageResizeError{
         message:
           "Unable to resize image (#{format_size(original_size)} raw, #{format_size(base64_size)} base64). " <>
             "Image exceeds the API limit and no image processing library is available. " <>
             "Install the `image` Hex package or manually resize the image."
       }}
    end
  end

  @spec do_compress(binary(), non_neg_integer(), String.t() | nil) ::
          {:ok, compressed_image_result()} | {:error, term()}
  defp do_compress(binary, max_bytes, original_media_type) do
    media_type = original_media_type || detect_format_from_buffer(binary) || "image/jpeg"
    original_size = byte_size(binary)

    if image_library_available?() do
      image_mod = get_image_module()

      {:ok, img} = image_mod.from_binary(binary)

      result =
        try_progressive_resizing(img, image_mod, media_type, max_bytes) ||
          try_jpeg_conversion(img, image_mod, max_bytes, 50) ||
          create_ultra_compressed(img, image_mod)

      {:ok, %{base64: Base.encode64(result), media_type: "image/jpeg", original_size: original_size}}
    else
      # No library — can't compress
      if original_size <= max_bytes do
        {:ok, %{base64: Base.encode64(binary), media_type: media_type, original_size: original_size}}
      else
        {:error, :compression_requires_image_library}
      end
    end
  end

  @spec try_progressive_resizing(term(), module(), String.t(), non_neg_integer()) ::
          binary() | nil
  defp try_progressive_resizing(img, image_mod, _media_type, max_bytes) do
    Enum.find_value([1.0, 0.75, 0.5, 0.25], fn scale ->
      try do
        {:ok, %{width: w, height: h}} = image_mod.shape(img)
        new_w = round(w * scale)
        new_h = round(h * scale)
        {:ok, resized} = image_mod.thumbnail(img, new_w, height: new_h, resize: :down)
        {:ok, out} = image_mod.to_binary(resized, suffix: ".jpg", quality: 80)

        if byte_size(out) <= max_bytes, do: out, else: nil
      rescue
        _ -> nil
      end
    end)
  end

  @spec try_jpeg_conversion(term(), module(), non_neg_integer(), non_neg_integer()) ::
          binary() | nil
  defp try_jpeg_conversion(img, image_mod, max_bytes, quality) do
    try do
      {:ok, resized} = image_mod.thumbnail(img, 600, height: 600, resize: :down)
      {:ok, out} = image_mod.to_binary(resized, suffix: ".jpg", quality: quality)
      if byte_size(out) <= max_bytes, do: out, else: nil
    rescue
      _ -> nil
    end
  end

  @spec create_ultra_compressed(term(), module()) :: binary()
  defp create_ultra_compressed(img, image_mod) do
    {:ok, resized} = image_mod.thumbnail(img, 400, height: 400, resize: :down)
    {:ok, out} = image_mod.to_binary(resized, suffix: ".jpg", quality: 20)
    out
  rescue
    _ -> <<>>
  end

  @spec compress_to_fit(binary(), module(), String.t()) :: binary() | nil
  defp compress_to_fit(binary, image_mod, media_type) do
    is_png = media_type == "image/png"

    try do
      {:ok, img} = image_mod.from_binary(binary)

      # Try format-preserving compression first
      compressed =
        if is_png do
          try do
            {:ok, out} = image_mod.to_binary(img, suffix: ".png", compression: 9)
            if byte_size(out) <= @image_target_raw_size, do: out, else: nil
          rescue
            _ -> nil
          end
        end

      compressed ||
        Enum.find_value(@jpeg_quality_steps, fn quality ->
          try do
            {:ok, out} = image_mod.to_binary(img, suffix: ".jpg", quality: quality)
            if byte_size(out) <= @image_target_raw_size, do: out, else: nil
          rescue
            _ -> nil
          end
        end) ||
        (
          {:ok, resized} =
            image_mod.thumbnail(img, @smaller_fallback_width,
              height: @smaller_fallback_width,
              resize: :down
            )

          {:ok, out} = image_mod.to_binary(resized, suffix: ".jpg", quality: 20)
          out
        )
    rescue
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Private — utility helpers
  # ---------------------------------------------------------------------------

  @spec compute_target_dimensions(non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp compute_target_dimensions(w, h) do
    w2 =
      if w > @image_max_width do
        @image_max_width
      else
        w
      end

    h2 =
      if h > @image_max_height do
        round(h * @image_max_height / h)
      else
        h
      end

    h3 =
      if w > @image_max_width do
        round(h2 * @image_max_width / w)
      else
        h2
      end

    {w2, h3}
  end

  @spec determine_final_media_type(binary(), media_type_string()) :: media_type_string()
  defp determine_final_media_type(buffer, fallback) do
    detect_format_from_buffer(buffer) || fallback
  end

  @spec normalize_ext(String.t()) :: media_type_string()
  defp normalize_ext(ext) do
    case String.downcase(ext) do
      "jpg" -> "image/jpeg"
      "jpeg" -> "image/jpeg"
      "png" -> "image/png"
      "gif" -> "image/gif"
      "webp" -> "image/webp"
      other -> "image/#{other}"
    end
  end

  @spec image_library_available?() :: boolean()
  defp image_library_available? do
    Code.ensure_loaded?(Image)
  end

  @spec get_image_module() :: module()
  defp get_image_module, do: Image

  @spec format_size(non_neg_integer()) :: String.t()
  defp format_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_size(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_size(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MB"
end
