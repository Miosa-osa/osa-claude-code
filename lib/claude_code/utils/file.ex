defmodule ClaudeCode.Utils.File do
  @moduledoc """
  File I/O helpers, line numbering, and path display utilities.

  Ported from: src/utils/file.ts

  ## Overview

  Provides the building blocks for Claude Code's file reading and editing
  tools: path existence checks, line-number annotation, display path
  formatting, similar-file detection, and atomic file writes.

  ## Constants

    * `max_output_size/0` — 0.25 MB (262,144 bytes)
    * `file_not_found_cwd_note/0` — Marker string embedded in ENOENT messages.

  ## Key Functions

    * `path_exists?/1` — Async-style stat-based existence check.
    * `add_line_numbers/2` — Prepend `N→` or `N\\t` prefixes to every line.
    * `strip_line_number_prefix/1` — Strip the `N→`/`N\\t` prefix from one line.
    * `get_display_path/1` — Show relative, tilde-prefixed, or absolute path.
    * `find_similar_file/1` — Find a same-name file with a different extension.
    * `convert_leading_tabs_to_spaces/1` — Expand leading tabs to 2-space pairs.
    * `suggest_path_under_cwd/2` — Suggest the corrected absolute path under cwd.
    * `is_file_within_read_size_limit/2` — True when file size ≤ limit.
    * `normalize_path_for_comparison/1` — Normalize for case-insensitive comparison.
    * `paths_equal?/2` — Platform-aware path equality.
  """

  alias ClaudeCode.Utils.Path, as: ClaudePath

  @max_output_size trunc(0.25 * 1024 * 1024)
  @file_not_found_cwd_note "Note: your current working directory is"

  @doc "Returns the maximum output file size in bytes (0.25 MB)."
  @spec max_output_size() :: pos_integer()
  def max_output_size, do: @max_output_size

  @doc "Returns the marker string embedded in file-not-found error messages."
  @spec file_not_found_cwd_note() :: String.t()
  def file_not_found_cwd_note, do: @file_not_found_cwd_note

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Returns `true` when `path` exists (file, directory, or other node).
  """
  @spec path_exists?(String.t()) :: boolean()
  def path_exists?(path) when is_binary(path) do
    case Elixir.File.stat(path) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Adds cat-`-n` style line numbers to `content`.

  When `:compact` is `true` (the default), uses `N\\t` format; otherwise uses
  the padded-arrow `     N→` format (6-char-wide number field).

  `start_line` is 1-indexed.

  ## Examples

      iex> ClaudeCode.Utils.File.add_line_numbers("hello\\nworld", 1)
      "1\\thello\\n2\\tworld"

      iex> ClaudeCode.Utils.File.add_line_numbers("hello", 1, compact: false)
      "     1→hello"
  """
  @spec add_line_numbers(String.t(), pos_integer(), keyword()) :: String.t()
  def add_line_numbers(content, start_line, opts \\ [])
  def add_line_numbers("", _start_line, _opts), do: ""

  def add_line_numbers(content, start_line, opts) when is_binary(content) do
    compact = Keyword.get(opts, :compact, true)
    lines = String.split(content, ~r/\r?\n/)

    lines
    |> Enum.with_index(start_line)
    |> Enum.map(fn {line, n} ->
      if compact do
        "#{n}\t#{line}"
      else
        num_str = Integer.to_string(n)

        if String.length(num_str) >= 6 do
          "#{num_str}\u2192#{line}"
        else
          "#{String.pad_leading(num_str, 6)}→#{line}"
        end
      end
    end)
    |> Enum.join("\n")
  end

  @doc """
  Strips the `N→` or `N\\t` line-number prefix from `line`.

  Returns the original string when no prefix is matched.

  ## Examples

      iex> ClaudeCode.Utils.File.strip_line_number_prefix("     1→hello")
      "hello"

      iex> ClaudeCode.Utils.File.strip_line_number_prefix("42\\tworld")
      "world"
  """
  @spec strip_line_number_prefix(String.t()) :: String.t()
  def strip_line_number_prefix(line) when is_binary(line) do
    case Regex.run(~r/^\s*\d+[→\t](.*)$/s, line) do
      [_, rest] -> rest
      _ -> line
    end
  end

  @doc """
  Returns a display-friendly path for `file_path`.

  Prefers the relative path (when it does not start with `..`), then a
  tilde-prefixed path for files inside the home directory, then the absolute
  path.
  """
  @spec get_display_path(String.t()) :: String.t()
  def get_display_path(file_path) when is_binary(file_path) do
    cwd = Elixir.File.cwd!()
    relative = Elixir.Path.relative_to(file_path, cwd)

    if not String.starts_with?(relative, "..") do
      relative
    else
      home = System.user_home!()
      sep = System.get_env("OS") == "Windows_NT" && "\\" || "/"

      if String.starts_with?(file_path, home <> sep) do
        "~" <> String.slice(file_path, String.length(home)..-1//1)
      else
        file_path
      end
    end
  end

  @doc """
  Finds a file with the same base name but a different extension in the same
  directory as `file_path`.

  Returns the file name (not full path) of the first match, or `nil`.
  """
  @spec find_similar_file(String.t()) :: String.t() | nil
  def find_similar_file(file_path) when is_binary(file_path) do
    dir = Elixir.Path.dirname(file_path)
    base = Elixir.Path.rootname(Elixir.Path.basename(file_path))

    case Elixir.File.ls(dir) do
      {:ok, files} ->
        Enum.find(files, fn f ->
          Elixir.Path.rootname(f) == base and
            Elixir.Path.join(dir, f) != file_path
        end)

      {:error, _} ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Expands leading tabs in each line of `content` to 2-space pairs.

  Returns `content` unchanged when no tabs are present (fast path).
  """
  @spec convert_leading_tabs_to_spaces(String.t()) :: String.t()
  def convert_leading_tabs_to_spaces(content) when is_binary(content) do
    if not String.contains?(content, "\t") do
      content
    else
      Regex.replace(~r/^\t+/m, content, fn tabs ->
        String.duplicate("  ", String.length(tabs))
      end)
    end
  end

  @doc """
  Suggests a corrected path under `cwd` when `requested_path` is not found.

  Detects the "dropped repo folder" pattern where the model constructs a path
  missing the current repo directory component.

  Returns the corrected path string, or `nil` when no candidate is found.
  """
  @spec suggest_path_under_cwd(String.t(), String.t() | nil) :: String.t() | nil
  def suggest_path_under_cwd(requested_path, cwd \\ nil) do
    cwd = cwd || Elixir.File.cwd!()
    cwd_parent = Elixir.Path.dirname(cwd)
    sep = "/"

    cwd_parent_prefix =
      if cwd_parent == sep, do: sep, else: cwd_parent <> sep

    if not String.starts_with?(requested_path, cwd_parent_prefix) or
         String.starts_with?(requested_path, cwd <> sep) or
         requested_path == cwd do
      nil
    else
      rel_from_parent = Elixir.Path.relative_to(requested_path, cwd_parent)
      corrected = Elixir.Path.join(cwd, rel_from_parent)

      if path_exists?(corrected) do
        corrected
      else
        nil
      end
    end
  end

  @doc """
  Returns `true` when the file at `file_path` exists and its size is at most
  `max_bytes` bytes (default: `max_output_size/0`).
  """
  @spec is_file_within_read_size_limit(String.t(), non_neg_integer()) :: boolean()
  def is_file_within_read_size_limit(file_path, max_bytes \\ @max_output_size)
      when is_binary(file_path) do
    case Elixir.File.stat(file_path) do
      {:ok, %{size: size}} -> size <= max_bytes
      {:error, _} -> false
    end
  end

  @doc """
  Normalises `file_path` for platform-aware string comparison.

  On Windows (detected via `OS` env var), converts `/` to `\\` and lowercases
  the path for case-insensitive comparison.
  """
  @spec normalize_path_for_comparison(String.t()) :: String.t()
  def normalize_path_for_comparison(file_path) when is_binary(file_path) do
    normalized = Elixir.Path.expand(file_path)

    if System.get_env("OS") == "Windows_NT" do
      normalized
      |> String.replace("/", "\\")
      |> String.downcase()
    else
      normalized
    end
  end

  @doc """
  Returns `true` when `path1` and `path2` refer to the same filesystem path.

  Handles Windows case-insensitivity.
  """
  @spec paths_equal?(String.t(), String.t()) :: boolean()
  def paths_equal?(path1, path2) do
    normalize_path_for_comparison(path1) == normalize_path_for_comparison(path2)
  end

  @doc """
  Returns the absolute and relative paths for `path`.

  Returns `%{absolute_path: String.t() | nil, relative_path: String.t() | nil}`.
  """
  @spec get_absolute_and_relative_paths(String.t() | nil) :: %{
          absolute_path: String.t() | nil,
          relative_path: String.t() | nil
        }
  def get_absolute_and_relative_paths(nil) do
    %{absolute_path: nil, relative_path: nil}
  end

  def get_absolute_and_relative_paths(path) when is_binary(path) do
    absolute = ClaudePath.expand_path(path)
    relative = Elixir.Path.relative_to(absolute, Elixir.File.cwd!())
    %{absolute_path: absolute, relative_path: relative}
  end
end
