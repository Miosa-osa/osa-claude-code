defmodule ClaudeCode.Memory.Scanner do
  @moduledoc """
  Filesystem memory scanner — scan a memory directory for `.md` files, parse
  their YAML frontmatter, and build a sorted header list.

  Ported from: src/memdir/memoryScan.ts

  Used by both `ClaudeCode.Memory.Relevance` (query-time recall) and
  `ClaudeCode.Services.ExtractMemories` (pre-injects the listing so the
  extraction agent doesn't spend a turn on `ls`).

  Single-pass design: `File.stat!/1` is called once per file to get both
  content and mtime, so we read-then-sort rather than stat-sort-read.
  """

  alias ClaudeCode.Memory.Types

  # Maximum number of memory files returned (sorted newest-first, then sliced).
  @max_memory_files 200

  # Only parse the first N lines of a memory file for frontmatter, avoiding
  # loading entire large files just to extract metadata.
  @frontmatter_max_lines 30

  @type memory_header :: %{
          filename: String.t(),
          file_path: String.t(),
          mtime_ms: integer(),
          description: String.t() | nil,
          type: Types.memory_type() | nil
        }

  @doc """
  Scan `memory_dir` for `.md` files (excluding `MEMORY.md`), parse their
  frontmatter, and return a list of `t:memory_header/0` sorted newest-first
  (capped at #{@max_memory_files} entries).

  Returns `[]` when the directory does not exist or is unreadable.
  """
  @spec scan_memory_files(String.t()) :: [memory_header()]
  def scan_memory_files(memory_dir) do
    case list_md_files(memory_dir) do
      {:error, _} ->
        []

      {:ok, md_files} ->
        md_files
        |> Enum.map(&build_header(memory_dir, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(& &1.mtime_ms, :desc)
        |> Enum.take(@max_memory_files)
    end
  end

  @doc """
  Format a list of `t:memory_header/0` as a text manifest: one line per file
  with `[type] filename (timestamp): description`.

  Used by both the recall-selector prompt and the extraction-agent prompt.
  """
  @spec format_memory_manifest([memory_header()]) :: String.t()
  def format_memory_manifest(memories) do
    memories
    |> Enum.map(&format_manifest_line/1)
    |> Enum.join("\n")
  end

  # ── Private helpers ──────────────────────────────────────────────────────────

  defp list_md_files(memory_dir) do
    with {:ok, entries} <- File.ls(memory_dir) do
      md_files =
        entries
        |> Enum.flat_map(fn entry ->
          full = Path.join(memory_dir, entry)

          cond do
            File.dir?(full) ->
              # Recurse one level (matches TS `readdir({ recursive: true })`
              # behaviour for shallow subdirectories like `team/`).
              case File.ls(full) do
                {:ok, sub_entries} ->
                  Enum.map(sub_entries, &Path.join(entry, &1))

                _ ->
                  []
              end

            true ->
              [entry]
          end
        end)
        |> Enum.filter(fn rel ->
          String.ends_with?(rel, ".md") and Path.basename(rel) != "MEMORY.md"
        end)

      {:ok, md_files}
    end
  end

  defp build_header(memory_dir, relative_path) do
    file_path = Path.join(memory_dir, relative_path)

    with {:ok, stat} <- File.stat(file_path, time: :posix),
         {:ok, content} <- read_first_lines(file_path, @frontmatter_max_lines),
         frontmatter <- parse_frontmatter(content) do
      mtime_ms = stat.mtime * 1000

      %{
        filename: relative_path,
        file_path: file_path,
        mtime_ms: mtime_ms,
        description: get_string(frontmatter, "description"),
        type: Types.parse_memory_type(Map.get(frontmatter, "type"))
      }
    else
      _ -> nil
    end
  end

  defp read_first_lines(path, max_lines) do
    case File.open(path, [:read, :utf8]) do
      {:ok, device} ->
        try do
          lines =
            Stream.repeatedly(fn -> IO.read(device, :line) end)
            |> Stream.take_while(&(&1 != :eof))
            |> Stream.map(fn
              {:error, _} -> :error
              line -> line
            end)
            |> Stream.reject(&(&1 == :error))
            |> Enum.take(max_lines)

          {:ok, Enum.join(lines)}
        after
          File.close(device)
        end

      error ->
        error
    end
  end

  # Minimal YAML frontmatter parser: extracts key: value pairs between --- markers.
  # Handles the simple flat structure used in memory files (no nested YAML).
  defp parse_frontmatter(content) do
    case Regex.run(~r/\A---\r?\n(.*?)\r?\n---/ms, content, capture: :all_but_first) do
      [yaml_block] ->
        yaml_block
        |> String.split(~r/\r?\n/)
        |> Enum.reduce(%{}, fn line, acc ->
          case Regex.run(~r/^(\w[\w-]*):\s*(.+)$/, String.trim(line)) do
            [_, key, value] -> Map.put(acc, key, String.trim(value))
            _ -> acc
          end
        end)

      _ ->
        %{}
    end
  end

  defp get_string(map, key) do
    case Map.get(map, key) do
      nil -> nil
      "" -> nil
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  defp format_manifest_line(%{type: type, filename: filename, mtime_ms: mtime_ms, description: desc}) do
    tag = if type, do: "[#{Types.memory_type_to_string(type)}] ", else: ""
    ts = mtime_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    if desc do
      "- #{tag}#{filename} (#{ts}): #{desc}"
    else
      "- #{tag}#{filename} (#{ts})"
    end
  end
end
