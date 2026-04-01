defmodule ClaudeCode.Constants.ApiLimits do
  @moduledoc """
  Anthropic API limits.

  These constants define server-side limits enforced by the Anthropic API.

  Last verified: 2025-12-22
  Source: api/api/schemas/messages/blocks/ and api/api/config.py

  Ported from src/constants/apiLimits.ts.
  """

  # ---------------------------------------------------------------------------
  # Image limits
  # ---------------------------------------------------------------------------

  @doc """
  Maximum base64-encoded image size accepted by the API (bytes in the base64
  string, not raw bytes).

  The API rejects images where the base64 string length exceeds this value.
  Note: base64 increases size by ~33% relative to the raw file.
  """
  def api_image_max_base64_size, do: 5 * 1024 * 1024

  @doc """
  Target raw image size to stay under the base64 API limit after encoding.

  Derived as: `raw_size = base64_limit * 3 / 4`.
  """
  def image_target_raw_size, do: div(api_image_max_base64_size() * 3, 4)

  @doc """
  Client-side maximum image width in pixels.

  The API internally resizes images larger than 1568 px (server-side), but
  these client-side limits (2000 px) are slightly larger to preserve quality
  when beneficial. The hard limit that actually causes errors is
  `api_image_max_base64_size/0`.
  """
  def image_max_width, do: 2_000

  @doc "Client-side maximum image height in pixels. See `image_max_width/0`."
  def image_max_height, do: 2_000

  # ---------------------------------------------------------------------------
  # PDF limits
  # ---------------------------------------------------------------------------

  @doc """
  Maximum raw PDF file size that fits within the API request limit after
  base64 encoding.

  The API has a 32 MB total request size limit. Base64 adds ~33%, so
  20 MB raw → ~27 MB base64, leaving room for conversation context.
  """
  def pdf_target_raw_size, do: 20 * 1024 * 1024

  @doc "Maximum number of pages in a PDF accepted by the API."
  def api_pdf_max_pages, do: 100

  @doc """
  Size threshold above which PDFs are extracted into page images instead of
  being sent as base64 document blocks (first-party API only).

  Non-first-party providers always use extraction regardless of size.
  """
  def pdf_extract_size_threshold, do: 3 * 1024 * 1024

  @doc """
  Maximum PDF file size for the page-extraction path. PDFs larger than
  this are rejected to avoid processing extremely large files.
  """
  def pdf_max_extract_size, do: 100 * 1024 * 1024

  @doc """
  Maximum number of PDF pages the Read tool will extract in a single call
  when the `pages` parameter is used.
  """
  def pdf_max_pages_per_read, do: 20

  @doc """
  PDFs with more pages than this threshold receive reference treatment on
  `@`-mention instead of being inlined into context.
  """
  def pdf_at_mention_inline_threshold, do: 10

  # ---------------------------------------------------------------------------
  # Media limits
  # ---------------------------------------------------------------------------

  @doc """
  Maximum number of media items (images + PDFs) allowed per API request.

  The API rejects requests exceeding this limit with a confusing error; we
  validate client-side to provide a clear error message.
  """
  def api_max_media_per_request, do: 100
end
