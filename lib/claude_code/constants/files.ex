defmodule ClaudeCode.Constants.Files do
  @moduledoc """
  File-related constants and helpers.

  Ported from: src/constants/files.ts
  """

  @doc """
  MapSet of binary file extensions to skip for text-based operations.

  These files cannot be meaningfully compared as text and are often large.
  """
  @spec binary_extensions() :: MapSet.t(String.t())
  def binary_extensions do
    MapSet.new([
      # Images
      ".png",
      ".jpg",
      ".jpeg",
      ".gif",
      ".bmp",
      ".ico",
      ".webp",
      ".tiff",
      ".tif",
      # Videos
      ".mp4",
      ".mov",
      ".avi",
      ".mkv",
      ".webm",
      ".wmv",
      ".flv",
      ".m4v",
      ".mpeg",
      ".mpg",
      # Audio
      ".mp3",
      ".wav",
      ".ogg",
      ".flac",
      ".aac",
      ".m4a",
      ".wma",
      ".aiff",
      ".opus",
      # Archives
      ".zip",
      ".tar",
      ".gz",
      ".bz2",
      ".7z",
      ".rar",
      ".xz",
      ".z",
      ".tgz",
      ".iso",
      # Executables / binaries
      ".exe",
      ".dll",
      ".so",
      ".dylib",
      ".bin",
      ".o",
      ".a",
      ".obj",
      ".lib",
      ".app",
      ".msi",
      ".deb",
      ".rpm",
      # Documents (PDF is here; FileReadTool excludes it at the call site)
      ".pdf",
      ".doc",
      ".docx",
      ".xls",
      ".xlsx",
      ".ppt",
      ".pptx",
      ".odt",
      ".ods",
      ".odp",
      # Fonts
      ".ttf",
      ".otf",
      ".woff",
      ".woff2",
      ".eot",
      # Bytecode / VM artifacts
      ".pyc",
      ".pyo",
      ".class",
      ".jar",
      ".war",
      ".ear",
      ".node",
      ".wasm",
      ".rlib",
      # Database files
      ".sqlite",
      ".sqlite3",
      ".db",
      ".mdb",
      ".idx",
      # Design / 3D
      ".psd",
      ".ai",
      ".eps",
      ".sketch",
      ".fig",
      ".xd",
      ".blend",
      ".3ds",
      ".max",
      # Flash
      ".swf",
      ".fla",
      # Lock / profiling data
      ".lockb",
      ".dat",
      ".data"
    ])
  end

  @doc """
  Returns `true` when `file_path` has a recognised binary file extension.
  """
  @spec has_binary_extension?(String.t()) :: boolean()
  def has_binary_extension?(file_path) do
    ext =
      file_path
      |> Path.extname()
      |> String.downcase()

    MapSet.member?(binary_extensions(), ext)
  end

  @doc """
  Number of bytes to read for binary-content detection.
  """
  def binary_check_size, do: 8_192

  @doc """
  Returns `true` when `binary` contains binary content.

  Checks for null bytes (strong indicator) or a high proportion of
  non-printable characters in the first `binary_check_size/0` bytes.
  """
  @spec binary_content?(binary()) :: boolean()
  def binary_content?(data) when is_binary(data) do
    check_size = min(byte_size(data), binary_check_size())
    <<chunk::binary-size(check_size), _::binary>> = data <> <<>>

    non_printable =
      for <<byte <- chunk>>, byte == 0 or (byte < 32 and byte not in [9, 10, 13]),
        reduce: 0 do
        acc -> acc + 1
      end

    # Null byte = definite binary
    has_null = :binary.match(chunk, <<0>>) != :nomatch

    has_null or non_printable / check_size > 0.3
  end
end
