defmodule ClaudeCode.Views.Diff do
  @moduledoc """
  Terminal rendering functions for file diffs and structured diff hunks.

  Ported from:
  - src/components/diff/DiffDetailView.tsx
  - src/components/diff/DiffDialog.tsx
  - src/components/diff/DiffFileList.tsx
  - src/components/StructuredDiff/Fallback.tsx

  All functions return iodata suitable for `IO.write/1`. No state is held.

  ## Diff hunk format

  A "hunk" is a map with the shape expected by the `diff` library and
  mirroring `StructuredPatchHunk` from the `diff` npm package:

      %{
        old_start: integer(),   # 1-indexed first old-file line
        old_lines: integer(),   # number of old-file lines in hunk
        new_start: integer(),   # 1-indexed first new-file line
        new_lines: integer(),   # number of new-file lines in hunk
        lines: [String.t()]     # diff lines; prefix: " " unchanged, "-" removed, "+" added
      }

  A file diff is a map:

      %{
        file_path: String.t(),
        hunks: [hunk()],
        is_large_file: boolean(),     # optional
        is_binary: boolean(),         # optional
        is_truncated: boolean(),      # optional
        is_untracked: boolean()       # optional (new file not yet staged)
      }

  ## Colors

  - Added lines   (`+`) — `:bright_green` fg
  - Removed lines (`-`) — `:bright_red` fg
  - Context lines (` `) — default fg
  - Line numbers          — `:bright_black` dim
  - File header           — `:bold` white
  - Dividers              — `:bright_black` dim
  """

  alias TermUI.ANSI
  alias ClaudeCode.Views.Messages

  @divider_width 60
  @context_label_width 8

  # ── Public API ────────────────────────────────────────────────────────────────

  @doc """
  Render a complete diff for a single file.

  Dispatches to specialised renderers for binary, large, untracked, and
  normal diff cases, matching the logic in `DiffDetailView.tsx`.
  """
  @spec render_file_diff(map()) :: iodata()
  def render_file_diff(%{file_path: file_path} = diff) do
    cond do
      Map.get(diff, :is_untracked) ->
        render_untracked_file(file_path)

      Map.get(diff, :is_binary) ->
        render_binary_file(file_path)

      Map.get(diff, :is_large_file) ->
        render_large_file(file_path, diff)

      true ->
        hunks = Map.get(diff, :hunks, [])
        render_normal_diff(file_path, hunks, diff)
    end
  end

  @doc """
  Render a list of changed files as a summary (file list view).

  Each entry in `files` is a map with at least `:file_path`. Additional
  optional keys mirror `DiffFileList`:
  - `:additions`  — integer count of added lines
  - `:deletions`  — integer count of removed lines
  - `:status`     — `:added | :modified | :deleted | :renamed`

  Mirrors: `DiffFileList.tsx`
  """
  @spec render_file_list([map()]) :: iodata()
  def render_file_list(files) when is_list(files) do
    Enum.map(files, &render_file_list_entry/1)
  end

  @doc """
  Render a single unified diff hunk.

  Lines prefixed with `+` are shown in green, `-` in red, ` ` (space) in the
  default color.
  """
  @spec render_hunk(map()) :: iodata()
  def render_hunk(%{old_start: old_start, new_start: new_start, lines: lines}) do
    header = render_hunk_header(old_start, new_start, length(lines))
    body = Enum.map(lines, &render_diff_line/1)
    [header, body]
  end

  def render_hunk(%{lines: lines}) do
    body = Enum.map(lines, &render_diff_line/1)
    [body]
  end

  @doc """
  Render a fallback plain-text diff when syntax/color diff modules are
  unavailable. Mirrors `StructuredDiff/Fallback.tsx`.
  """
  @spec render_fallback_diff(String.t()) :: iodata()
  def render_fallback_diff(raw_diff) when is_binary(raw_diff) do
    raw_diff
    |> String.split("\n")
    |> Enum.map(&render_diff_line/1)
    |> Enum.intersperse("\n")
  end

  @doc """
  Render a diff dialog header — file path + change summary counts.

  Mirrors: `DiffDialog.tsx` header section.
  """
  @spec render_diff_dialog_header(map()) :: iodata()
  def render_diff_dialog_header(%{file_path: file_path} = opts) do
    adds = Map.get(opts, :additions)
    dels = Map.get(opts, :deletions)

    counts =
      cond do
        adds && dels ->
          [
            " ",
            ANSI.foreground(:bright_green),
            "+",
            Integer.to_string(adds),
            ANSI.reset(),
            " ",
            ANSI.foreground(:bright_red),
            "-",
            Integer.to_string(dels),
            ANSI.reset()
          ]

        adds ->
          [" ", ANSI.foreground(:bright_green), "+", Integer.to_string(adds), ANSI.reset()]

        dels ->
          [" ", ANSI.foreground(:bright_red), "-", Integer.to_string(dels), ANSI.reset()]

        true ->
          []
      end

    [ANSI.bold(), file_path, ANSI.reset(), counts, "\n"]
  end

  # ── Private helpers ───────────────────────────────────────────────────────────

  defp render_untracked_file(file_path) do
    [
      ANSI.bold(),
      file_path,
      ANSI.reset(),
      Messages.dim(" (untracked)"),
      "\n",
      render_divider(),
      Messages.dim(["New file not yet staged.\n", "Run `git add #{file_path}` to see line counts."]),
      "\n"
    ]
  end

  defp render_binary_file(file_path) do
    [
      ANSI.bold(),
      file_path,
      ANSI.reset(),
      "\n",
      render_divider(),
      Messages.dim("Binary file - cannot display diff"),
      "\n"
    ]
  end

  defp render_large_file(file_path, diff) do
    hunks = Map.get(diff, :hunks, [])
    is_truncated = Map.get(diff, :is_truncated, false)

    truncation_notice =
      if is_truncated,
        do: [Messages.dim("(diff truncated — file too large)"), "\n"],
        else: []

    [
      ANSI.bold(),
      file_path,
      ANSI.reset(),
      Messages.dim(" (large file)"),
      "\n",
      render_divider(),
      truncation_notice,
      Enum.map(hunks, &render_hunk/1)
    ]
  end

  defp render_normal_diff(file_path, hunks, diff) do
    is_truncated = Map.get(diff, :is_truncated, false)

    truncation_notice =
      if is_truncated,
        do: [Messages.dim("(diff truncated)"), "\n"],
        else: []

    [
      ANSI.bold(),
      file_path,
      ANSI.reset(),
      "\n",
      render_divider(),
      truncation_notice,
      Enum.map(hunks, &render_hunk/1)
    ]
  end

  defp render_hunk_header(old_start, new_start, line_count) do
    label =
      "@@ -#{old_start},#{line_count} +#{new_start},#{line_count} @@"
      |> String.pad_trailing(@context_label_width)

    [Messages.dim(label), "\n"]
  end

  defp render_diff_line("+" <> rest) do
    [ANSI.foreground(:bright_green), "+", rest, ANSI.reset(), "\n"]
  end

  defp render_diff_line("-" <> rest) do
    [ANSI.foreground(:bright_red), "-", rest, ANSI.reset(), "\n"]
  end

  defp render_diff_line(" " <> rest) do
    [" ", rest, "\n"]
  end

  defp render_diff_line(line) do
    # Fallback: pass through (e.g., bare lines without prefix, or raw diff output)
    [line, "\n"]
  end

  defp render_file_list_entry(%{file_path: file_path} = entry) do
    status = Map.get(entry, :status, :modified)
    adds = Map.get(entry, :additions)
    dels = Map.get(entry, :deletions)

    status_indicator =
      case status do
        :added -> [ANSI.foreground(:bright_green), "A", ANSI.reset(), " "]
        :deleted -> [ANSI.foreground(:bright_red), "D", ANSI.reset(), " "]
        :renamed -> [ANSI.foreground(:bright_yellow), "R", ANSI.reset(), " "]
        _ -> [ANSI.foreground(:bright_blue), "M", ANSI.reset(), " "]
      end

    add_str =
      if adds, do: [ANSI.foreground(:bright_green), "+#{adds}", ANSI.reset(), " "], else: []

    del_str =
      if dels, do: [ANSI.foreground(:bright_red), "-#{dels}", ANSI.reset()], else: []

    [status_indicator, file_path, " ", add_str, del_str, "\n"]
  end

  defp render_divider do
    [Messages.dim(String.duplicate("─", @divider_width)), "\n"]
  end
end
