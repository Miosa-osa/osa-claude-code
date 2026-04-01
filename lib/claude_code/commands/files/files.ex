defmodule ClaudeCode.Commands.Files do
  @moduledoc """
  Files command — lists all files currently in context (i.e., files that have
  been read during the current session and are held in the read-file state
  cache).

  Ported from: src/commands/files/files.ts

  The TS source is gated on `USER_TYPE === 'ant'`. We preserve this via the
  same environment variable check.

  The command reads the file state cache key set and returns relative paths
  from the current working directory.
  """

  # ─────────────────────────────────────────────────────────────────────────────
  # Command metadata
  # ─────────────────────────────────────────────────────────────────────────────

  def name, do: "files"
  def description, do: "List all files currently in context"
  def enabled?, do: System.get_env("USER_TYPE") == "ant"
  def supports_non_interactive?, do: true

  # ─────────────────────────────────────────────────────────────────────────────
  # Execution
  # ─────────────────────────────────────────────────────────────────────────────

  @doc """
  List all files currently in the read-file state cache.

  `file_state_keys` — list of absolute paths that have been read.

  Returns `{:ok, text}` where `text` is a newline-delimited list of paths
  relative to `cwd`, or a "No files in context" message if the list is empty.
  """
  @spec run([String.t()], String.t() | nil) :: {:ok, String.t()}
  def run(file_state_keys, cwd \\ nil) do
    cwd = cwd || File.cwd!()

    if file_state_keys == [] do
      {:ok, "No files in context"}
    else
      file_list =
        file_state_keys
        |> Enum.map(&relative_path(&1, cwd))
        |> Enum.sort()
        |> Enum.join("\n")

      {:ok, "Files in context:\n#{file_list}"}
    end
  end

  @doc "Make `path` relative to `base`. Returns the original path if it cannot be relativised."
  @spec relative_path(String.t(), String.t()) :: String.t()
  def relative_path(path, base) do
    case Path.relative_to(path, base) do
      ^path ->
        # Path.relative_to returns the original when it cannot relativise.
        path

      relative ->
        relative
    end
  end
end
