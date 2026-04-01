defmodule ClaudeCode.Tools.FileRead do
  @moduledoc """
  Read a file from the local filesystem.

  Ported from: src/tools/FileReadTool/FileReadTool.ts

  Key behaviours:
  - Returns file content with line numbers in `cat -n` format
    (`      N\tline content`), starting at 1.
  - `offset` (1-based) and `limit` allow reading a slice of a large file.
  - Binary files are detected by scanning the first 8 KB for null bytes; they
    return an error rather than raw binary content.
  - Image files (PNG, JPG, JPEG, GIF, WEBP) are base64-encoded and returned as
    a structured map so callers can build an `image` content block for the API.
  - PDF page ranges (`pages`: `"1"`, `"1-5"`) return extracted text using
    `pdftotext` when available; a clear install hint is returned otherwise.
  - Symlinks are resolved to their real targets before any permission checks.
  - Blocked device paths (e.g. `/dev/zero`, `/dev/random`) are rejected.
  """

  use ClaudeCode.Tool

  alias ClaudeCode.Permissions.Filesystem

  # Maximum lines returned when no limit is specified.
  @max_lines 2_000

  # Files larger than this are refused unless offset/limit are provided.
  @max_file_size_bytes 10 * 1024 * 1024

  @image_extensions ~w[png jpg jpeg gif webp]

  @pdf_max_pages 20

  # Device paths that would block or produce infinite output.
  @blocked_device_paths ~w[
    /dev/zero /dev/random /dev/urandom /dev/full
    /dev/stdin /dev/tty /dev/console
    /dev/stdout /dev/stderr
    /dev/fd/0 /dev/fd/1 /dev/fd/2
  ]

  # ── Required callbacks ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def name, do: "Read"

  @impl ClaudeCode.Tool
  def description do
    """
    Reads a file from the local filesystem. You can access any file directly by using this tool.
    Assume this tool is able to read all files on the machine. If the User provides a path to a \
    file assume that path is valid. It is okay to read a file that does not exist; an error will \
    be returned.

    Usage:
    - The file_path parameter must be an absolute path, not a relative path
    - By default, it reads up to #{@max_lines} lines starting from the beginning of the file
    - When you already know which part of the file you need, only read that part. This can be \
    important for larger files.
    - Results are returned using cat -n format, with line numbers starting at 1
    - This tool allows Claude Code to read images (eg PNG, JPG, etc). When reading an image file \
    the contents are presented visually as Claude Code is a multimodal LLM.
    - This tool can read PDF files (.pdf). For large PDFs (more than 10 pages), you MUST provide \
    the pages parameter to read specific page ranges (e.g., pages: "1-5"). Reading a large PDF \
    without the pages parameter will fail. Maximum #{@pdf_max_pages} pages per request.
    - This tool can only read files, not directories. To read a directory, use an ls command via \
    the Bash tool.
    - You will regularly be asked to read screenshots. If the user provides a path to a \
    screenshot, ALWAYS use this tool to view the file at the path. This tool will work with all \
    temporary file paths.
    - If you read a file that exists but has empty contents you will receive a system reminder \
    warning in place of file contents.
    """
  end

  @impl ClaudeCode.Tool
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "file_path" => %{
          "type" => "string",
          "description" => "The absolute path to the file to read"
        },
        "offset" => %{
          "type" => "integer",
          "description" =>
            "The line number to start reading from. Only provide if the file is too large to read at once",
          "minimum" => 0
        },
        "limit" => %{
          "type" => "integer",
          "description" =>
            "The number of lines to read. Only provide if the file is too large to read at once.",
          "minimum" => 1
        },
        "pages" => %{
          "type" => "string",
          "description" =>
            "Page range for PDF files (e.g., \"1-5\", \"3\", \"10-20\"). " <>
              "Only applicable to PDF files. Maximum #{@pdf_max_pages} pages per request."
        }
      },
      "required" => ["file_path"]
    }
  end

  @impl ClaudeCode.Tool
  def execute(params, context) do
    file_path =
      (Map.get(params, "file_path") || Map.get(params, :file_path, ""))
      |> Path.expand()

    offset = parse_non_neg_integer(Map.get(params, "offset") || Map.get(params, :offset))
    limit = parse_pos_integer(Map.get(params, "limit") || Map.get(params, :limit))
    pages = Map.get(params, "pages") || Map.get(params, :pages)

    working_directory =
      Map.get(context, :working_directory, File.cwd!()) |> Path.expand()

    resolved = resolve_symlinks(file_path)

    with :ok <- check_blocked_device(resolved),
         :ok <- check_not_directory(resolved) do
      ext = Path.extname(resolved) |> String.downcase() |> String.trim_leading(".")

      result =
        cond do
          ext == "pdf" -> read_pdf(resolved, pages, working_directory)
          ext in @image_extensions -> read_image(resolved)
          true -> read_text_file(resolved, offset, limit)
        end

      case result do
        {:ok, data} -> {:ok, ClaudeCode.Tool.ok_result(data)}
        {:error, _} = err -> err
      end
    end
  end

  # ── Optional overrides ────────────────────────────────────────────────────────

  @impl ClaudeCode.Tool
  def validate_input(params, _context) do
    path = Map.get(params, "file_path") || Map.get(params, :file_path, "")

    cond do
      !is_binary(path) or path == "" ->
        {:error, "file_path is required", 1}

      Path.type(Path.expand(path)) != :absolute ->
        # Path.expand always returns absolute; this guard is a logical safeguard.
        {:error, "file_path must be an absolute path", 2}

      true ->
        :ok
    end
  end

  @impl ClaudeCode.Tool
  def check_permissions(params, context) do
    file_path =
      (Map.get(params, "file_path") || Map.get(params, :file_path, ""))
      |> Path.expand()

    permission_ctx = Map.get(context, :tool_permission_context, %{})
    denied_rules = Map.get(permission_ctx, :always_deny_rules, %{})
    denied_paths = extract_path_rules(denied_rules)

    # Explicit deny rules always win.
    if Enum.any?(denied_paths, &String.starts_with?(file_path, &1)) do
      :deny
    else
      # Enforce working-directory containment for reads.  Files inside the
      # session's working directories are allowed outright; files outside
      # require an explicit user permission grant.
      working_dirs =
        permission_ctx
        |> Map.get(:working_directories, [])
        |> List.wrap()

      case Filesystem.check_read_path(file_path, working_dirs) do
        :allowed ->
          :allow

        {:blocked, reason} ->
          {:ask,
           "Claude wants to read #{file_path}, which is outside the working directory. " <>
             "Reason: #{reason}. Allow this?"}
      end
    end
  end

  @impl ClaudeCode.Tool
  def read_only?(_params), do: true

  @impl ClaudeCode.Tool
  def concurrency_safe?(_params), do: true

  @impl ClaudeCode.Tool
  def max_result_size_bytes, do: :infinity

  @impl ClaudeCode.Tool
  def search_hint, do: "read file contents, view source code, inspect files"

  @impl ClaudeCode.Tool
  def to_auto_classifier_input(%{"file_path" => path}), do: path
  def to_auto_classifier_input(_), do: ""

  @impl ClaudeCode.Tool
  def get_path(%{"file_path" => path}), do: Path.expand(path)
  def get_path(_), do: nil

  @impl ClaudeCode.Tool
  def strict?, do: true

  # ── Private helpers ───────────────────────────────────────────────────────────

  # Flatten per-source rule maps into a list of path prefixes.
  defp extract_path_rules(rules_by_source) do
    rules_by_source
    |> Map.values()
    |> List.flatten()
    |> Enum.flat_map(fn
      {_tool, path} when is_binary(path) -> [path]
      _ -> []
    end)
  end

  defp resolve_symlinks(path) do
    case File.read_link(path) do
      {:ok, target} ->
        resolved =
          if Path.type(target) == :absolute do
            target
          else
            Path.join(Path.dirname(path), target) |> Path.expand()
          end

        resolve_symlinks(resolved)

      {:error, _} ->
        path
    end
  end

  defp check_blocked_device(path) do
    if path in @blocked_device_paths or blocked_proc_fd?(path) do
      {:error, "Reading from #{path} is not allowed (blocked device path)"}
    else
      :ok
    end
  end

  defp blocked_proc_fd?(path) do
    String.starts_with?(path, "/proc/") and
      (String.ends_with?(path, "/fd/0") or
         String.ends_with?(path, "/fd/1") or
         String.ends_with?(path, "/fd/2"))
  end

  defp check_not_directory(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        {:error,
         "#{path} is a directory. " <>
           "To list a directory, use the Bash tool with `ls`."}

      {:ok, _} ->
        :ok

      {:error, :enoent} ->
        {:error, "File not found: #{path}"}

      {:error, reason} ->
        {:error, "Cannot access #{path}: #{:file.format_error(reason)}"}
    end
  end

  # ── Text file reading ─────────────────────────────────────────────────────────

  defp read_text_file(path, offset, limit) do
    with {:ok, stat} <- File.stat(path),
         :ok <- check_file_size(stat, offset, limit),
         {:ok, content} <- File.read(path) do
      if binary_file?(content) do
        {:error,
         "#{path} appears to be a binary file. Use a dedicated tool to inspect binary files."}
      else
        format_text(path, content, offset, limit)
      end
    else
      {:error, :enoent} ->
        {:error, "File not found: #{path}"}

      {:error, reason} when is_atom(reason) ->
        {:error, "Failed to read #{path}: #{:file.format_error(reason)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_file_size(%File.Stat{size: size}, nil, nil)
       when size > @max_file_size_bytes do
    {:error,
     "File is too large (#{format_bytes(size)}). " <>
       "Use offset and limit parameters to read specific portions of the file."}
  end

  defp check_file_size(_, _, _), do: :ok

  defp format_text(path, content, offset, limit) do
    lines = String.split(content, "\n")
    total_lines = length(lines)

    # offset is 1-based (matches cat -n line numbers); convert to 0-based index.
    start_idx = if offset && offset > 0, do: offset - 1, else: 0
    start_idx = max(0, start_idx)
    effective_limit = limit || @max_lines

    slice = lines |> Enum.drop(start_idx) |> Enum.take(effective_limit)
    num_lines = length(slice)

    text =
      if content == "" do
        "[This file exists but has empty contents]"
      else
        slice
        |> Enum.with_index(start_idx + 1)
        |> Enum.map_join("\n", fn {line, n} ->
          String.pad_leading(Integer.to_string(n), 6) <> "\t" <> line
        end)
      end

    {:ok,
     %{
       type: "text",
       file_path: path,
       content: text,
       num_lines: num_lines,
       start_line: start_idx + 1,
       total_lines: total_lines
     }}
  end

  # ── Image reading ─────────────────────────────────────────────────────────────

  defp read_image(path) do
    case File.read(path) do
      {:ok, data} ->
        media_type = detect_media_type(path, data)
        encoded = Base.encode64(data)

        {:ok,
         %{
           type: "image",
           source: %{
             type: "base64",
             media_type: media_type,
             data: encoded
           }
         }}

      {:error, reason} ->
        {:error, "Failed to read image #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp detect_media_type(path, data) do
    cond do
      match?(<<0x89, "PNG", _::binary>>, data) -> "image/png"
      match?(<<0xFF, 0xD8, _::binary>>, data) -> "image/jpeg"
      match?(<<"GIF8", _::binary>>, data) -> "image/gif"
      match?(<<"RIFF", _::32, "WEBP", _::binary>>, data) -> "image/webp"
      true -> media_type_from_ext(path)
    end
  end

  defp media_type_from_ext(path) do
    case Path.extname(path) |> String.downcase() do
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      _ -> "application/octet-stream"
    end
  end

  # ── PDF reading ───────────────────────────────────────────────────────────────

  defp read_pdf(path, pages, working_directory) do
    case parse_page_range(pages) do
      {:error, reason} -> {:error, reason}
      range -> extract_pdf_text(path, range, working_directory)
    end
  end

  defp parse_page_range(nil), do: nil

  defp parse_page_range(pages) when is_binary(pages) do
    cond do
      String.match?(pages, ~r/^\d+$/) ->
        {:single, String.to_integer(pages)}

      String.match?(pages, ~r/^\d+-\d+$/) ->
        [first, last] =
          String.split(pages, "-") |> Enum.map(&String.to_integer/1)

        span = last - first + 1

        if span > @pdf_max_pages do
          {:error,
           "PDF page range too large. Maximum #{@pdf_max_pages} pages per request. " <>
             "Requested #{span} pages (#{pages})."}
        else
          {:range, first, last}
        end

      true ->
        {:error,
         "Invalid page range: #{inspect(pages)}. " <>
           "Use formats like \"1\", \"1-5\", or \"10-20\"."}
    end
  end

  defp extract_pdf_text(path, range, working_directory) do
    cond do
      not pdftotext_available?() ->
        {:error,
         "PDF reading requires `pdftotext` (poppler-utils). " <>
           "Install with: apt-get install poppler-utils (or brew install poppler on macOS)."}

      # Reject paths outside the session working directory to prevent pdftotext
      # from being used as a bypass to read arbitrary host filesystem paths that
      # were not approved through the normal permission check flow.
      not String.starts_with?(path, working_directory <> "/") and path != working_directory ->
        {:error,
         "PDF path #{path} is outside the allowed working directory #{working_directory}"}

      true ->
        run_pdftotext(path, range)
    end
  end

  defp pdftotext_available? do
    System.find_executable("pdftotext") != nil
  end

  defp run_pdftotext(path, range) do
    page_args =
      case range do
        nil -> []
        {:single, n} -> ["-f", Integer.to_string(n), "-l", Integer.to_string(n)]
        {:range, first, last} -> ["-f", Integer.to_string(first), "-l", Integer.to_string(last)]
      end

    args = ["-layout"] ++ page_args ++ [path, "-"]

    case System.cmd("pdftotext", args, stderr_to_stdout: false) do
      {output, 0} ->
        format_text(path, output, nil, nil)

      {_output, code} ->
        {:error, "pdftotext exited with code #{code} while processing #{path}"}
    end
  end

  # ── Utility ───────────────────────────────────────────────────────────────────

  defp binary_file?(content) do
    sample = binary_part(content, 0, min(byte_size(content), 8_192))
    String.contains?(sample, <<0>>)
  end

  defp format_bytes(bytes) when bytes < 1_024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1_024, 1)} KB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  defp parse_non_neg_integer(nil), do: nil
  defp parse_non_neg_integer(v) when is_integer(v) and v >= 0, do: v
  defp parse_non_neg_integer(v) when is_integer(v), do: nil

  defp parse_non_neg_integer(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_non_neg_integer(_), do: nil

  defp parse_pos_integer(nil), do: nil
  defp parse_pos_integer(v) when is_integer(v) and v > 0, do: v
  defp parse_pos_integer(v) when is_integer(v), do: nil

  defp parse_pos_integer(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_pos_integer(_), do: nil
end
