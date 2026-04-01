defmodule ClaudeCode.Utils.Path do
  @moduledoc """
  Path expansion, normalisation, and safety helpers.

  Ported from: src/utils/path.ts

  ## Overview

  Provides a small set of path utilities that are safe for use in both
  interactive and non-interactive contexts.  All functions handle tilde (`~`)
  expansion, relative-path resolution, and cross-platform concerns.

  ## Key Functions

    * `expand_path/2` — Expands `~`, resolves relative paths, sanitises null bytes.
    * `to_relative_path/2` — Makes an absolute path relative to a base directory,
      keeping it absolute when the result would escape the base.
    * `get_directory_for_path/1` — Returns the directory containing a path.
    * `contains_path_traversal/1` — Detects `../` sequences.
    * `normalize_path_for_config_key/1` — Forward-slash normalisation for JSON keys.
    * `sanitize_path/1` — Removes null bytes and normalises separators.
  """

  @doc """
  Expands a path that may contain tilde notation (`~`) to an absolute path.

  ## Parameters

    * `path` — The path string to expand.  May be relative, absolute, or start
      with `~` / `~/`.
    * `base_dir` — The base directory for resolving relative paths.
      Defaults to `File.cwd!/0`.

  ## Raises

    * `ArgumentError` if `path` contains null bytes.

  ## Examples

      iex> home = System.user_home!()
      iex> ClaudeCode.Utils.Path.expand_path("~")
      home

      iex> ClaudeCode.Utils.Path.expand_path("./src", "/project")
      "/project/src"
  """
  @spec expand_path(String.t(), String.t() | nil) :: String.t()
  def expand_path(path, base_dir \\ nil) when is_binary(path) do
    actual_base =
      base_dir ||
        (try do
           File.cwd!()
         rescue
           _ -> System.user_home!()
         end)

    if String.contains?(path, "\0") or String.contains?(actual_base, "\0") do
      raise ArgumentError, "Path contains null bytes"
    end

    trimmed = String.trim(path)

    cond do
      trimmed == "" ->
        Path.expand(actual_base)

      trimmed == "~" ->
        System.user_home!()

      String.starts_with?(trimmed, "~/") ->
        Path.join(System.user_home!(), String.slice(trimmed, 2..-1//1))

      Path.type(trimmed) == :absolute ->
        Path.expand(trimmed)

      true ->
        Path.expand(trimmed, actual_base)
    end
  end

  @doc """
  Converts an absolute path to a relative path from `base_dir`.

  If the resulting relative path would escape `base_dir` (i.e., starts with
  `..`), the original `absolute_path` is returned unchanged so it stays
  unambiguous.

  ## Examples

      iex> ClaudeCode.Utils.Path.to_relative_path("/project/src/foo.ex", "/project")
      "src/foo.ex"

      iex> ClaudeCode.Utils.Path.to_relative_path("/other/file.ex", "/project")
      "/other/file.ex"
  """
  @spec to_relative_path(String.t(), String.t()) :: String.t()
  def to_relative_path(absolute_path, base_dir \\ nil) do
    base =
      base_dir ||
        (try do
           File.cwd!()
         rescue
           _ -> System.user_home!()
         end)
    relative = Path.relative_to(absolute_path, base)

    if String.starts_with?(relative, "..") do
      absolute_path
    else
      relative
    end
  end

  @doc """
  Gets the directory path for a given file or directory path.

  If the path is an existing directory, it is returned as-is.  Otherwise the
  parent directory is returned.
  """
  @spec get_directory_for_path(String.t()) :: String.t()
  def get_directory_for_path(path) do
    absolute = expand_path(path)

    # Skip UNC paths to prevent NTLM credential leaks
    if String.starts_with?(absolute, "\\\\") or String.starts_with?(absolute, "//") do
      Path.dirname(absolute)
    else
      if File.dir?(absolute) do
        absolute
      else
        Path.dirname(absolute)
      end
    end
  end

  @doc """
  Returns true if `path` contains directory traversal sequences (`../` or `..\`).

  ## Examples

      iex> ClaudeCode.Utils.Path.contains_path_traversal("../secret")
      true

      iex> ClaudeCode.Utils.Path.contains_path_traversal("src/foo.ex")
      false
  """
  @spec contains_path_traversal(String.t()) :: boolean()
  def contains_path_traversal(path) do
    Regex.match?(~r{(?:^|[/\\])\.\.(?:[/\\]|$)}, path)
  end

  @doc """
  Normalises a path for use as a JSON config key.

  Converts all backslashes to forward slashes and applies standard path
  normalisation.  This ensures consistent JSON serialisation across platforms.

  ## Examples

      iex> ClaudeCode.Utils.Path.normalize_path_for_config_key("C:\\\\Users\\\\foo")
      "C:/Users/foo"
  """
  @spec normalize_path_for_config_key(String.t()) :: String.t()
  def normalize_path_for_config_key(path) do
    path
    |> Path.expand()
    |> String.replace("\\", "/")
  end

  @doc """
  Removes null bytes and normalises path separators.

  On Unix systems the path is returned with forward slashes.  On Windows-style
  paths, backslashes are preserved (run only on Windows if needed).
  """
  @spec sanitize_path(String.t()) :: String.t()
  def sanitize_path(path) do
    path
    |> String.replace("\0", "")
    |> String.replace("\\", "/")
  end
end
