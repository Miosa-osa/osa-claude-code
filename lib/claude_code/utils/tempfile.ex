defmodule ClaudeCode.Utils.Tempfile do
  @moduledoc """
  Temporary file path generation.

  Ported from: src/utils/tempfile.ts

  ## Overview

  Generates temporary file paths suitable for short-lived files created
  during a Claude Code session.

  ## Key Functions

    * `generate_temp_file_path/3` — Generates a temp file path, optionally
      deriving the identifier from a SHA-256 content hash for cross-process
      stability.
  """

  @doc """
  Generates a temporary file path.

  ## Parameters

    * `prefix` — Optional prefix for the temp file name (default `"claude-prompt"`).
    * `extension` — Optional extension (default `".md"`).
    * `opts` — Keyword list; accepts `:content_hash` (a string to hash for a
      stable identifier).

  ## Content Hash

  When `:content_hash` is provided, the file name identifier is derived from
  the first 16 hex characters of `SHA-256(content_hash)`.  This produces a
  path that is stable across process boundaries — any process with the same
  content gets the same path.

  Use this when the path ends up in content sent to the Anthropic API (e.g.,
  sandbox deny-lists in tool descriptions), because a random UUID would
  change on every subprocess spawn and invalidate the prompt-cache prefix.

  ## Examples

      iex> path = ClaudeCode.Utils.Tempfile.generate_temp_file_path()
      iex> String.starts_with?(path, System.tmp_dir!())
      true

      iex> p1 = ClaudeCode.Utils.Tempfile.generate_temp_file_path("p", ".md", content_hash: "stable")
      iex> p2 = ClaudeCode.Utils.Tempfile.generate_temp_file_path("p", ".md", content_hash: "stable")
      iex> p1 == p2
      true
  """
  @spec generate_temp_file_path(String.t(), String.t(), keyword()) :: String.t()
  def generate_temp_file_path(prefix \\ "claude-prompt", extension \\ ".md", opts \\ []) do
    id =
      case Keyword.get(opts, :content_hash) do
        nil ->
          ClaudeCode.Utils.UUID.generate()

        content ->
          :crypto.hash(:sha256, content)
          |> Base.encode16(case: :lower)
          |> String.slice(0, 16)
      end

    Path.join(System.tmp_dir!(), "#{prefix}-#{id}#{extension}")
  end
end
