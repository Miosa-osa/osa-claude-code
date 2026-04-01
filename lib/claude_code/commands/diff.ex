defmodule ClaudeCode.Commands.Diff do
  @moduledoc """
  Diff command — shows uncommitted changes and per-turn diffs.

  Ported from: src/commands/diff/index.ts + src/commands/diff/diff.tsx

  In the TypeScript source the diff command renders a React/Ink `DiffDialog`
  component that presents a TUI pane with per-message diffs and the overall
  working-tree diff. In this Elixir port the UI layer is outside scope; the
  command's `execute/2` callback returns structured diff data that the calling
  shell / TUI layer can render.

  ## Data returned by `execute/2`

  ```
  {:diff,
    %{
      working_tree: %{staged: String.t(), unstaged: String.t()},
      per_turn: [%{turn: non_neg_integer(), diff: String.t()}]
    }
  }
  ```

  The `working_tree` map contains the output of `git diff --cached` (staged)
  and `git diff` (unstaged). `per_turn` is built from the messages in context
  by diffing consecutive file snapshots when they are present.
  """

  @behaviour ClaudeCode.Commands.Command

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/diff"

  @impl true
  def description, do: "View uncommitted changes and per-turn diffs"

  @impl true
  def aliases, do: []

  @impl true
  def execute(_args, context) do
    staged = run_git("diff --cached")
    unstaged = run_git("diff")
    per_turn = build_per_turn_diffs(Map.get(context, :messages, []))

    {:diff,
     %{
       working_tree: %{staged: staged, unstaged: unstaged},
       per_turn: per_turn
     }}
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp run_git(sub_command) do
    args = String.split(sub_command, " ")

    case System.cmd("git", args, stderr_to_stdout: true) do
      {output, _} -> output
    end
  end

  # Build per-turn diffs from message file-history snapshots when available.
  # Each message that carries a `file_snapshot` map is compared with the
  # previous snapshot to produce a unified diff string.
  defp build_per_turn_diffs(messages) do
    messages
    |> Enum.with_index()
    |> Enum.reduce({[], nil}, fn {msg, idx}, {acc, prev_snapshot} ->
      current_snapshot = Map.get(msg, :file_snapshot)

      diff_entry =
        if current_snapshot && prev_snapshot do
          %{turn: idx, diff: snapshot_diff(prev_snapshot, current_snapshot)}
        else
          %{turn: idx, diff: ""}
        end

      {acc ++ [diff_entry], current_snapshot || prev_snapshot}
    end)
    |> elem(0)
    |> Enum.filter(fn %{diff: d} -> d != "" end)
  end

  # Produces a unified-diff string comparing two file-snapshot maps.
  # Each snapshot maps file_path => file_content (string).
  defp snapshot_diff(before_map, after_map) do
    all_paths =
      (Map.keys(before_map) ++ Map.keys(after_map))
      |> Enum.uniq()
      |> Enum.sort()

    all_paths
    |> Enum.flat_map(fn path ->
      before_content = Map.get(before_map, path, "")
      after_content = Map.get(after_map, path, "")

      if before_content == after_content do
        []
      else
        # Write to temp files and use the system diff tool for a proper unified diff.
        tmp_before = System.tmp_dir!() |> Path.join("claude_diff_before_#{:erlang.unique_integer([:positive])}")
        tmp_after = System.tmp_dir!() |> Path.join("claude_diff_after_#{:erlang.unique_integer([:positive])}")

        File.write!(tmp_before, before_content)
        File.write!(tmp_after, after_content)

        result =
          case System.cmd("diff", ["-u", "--label", "a/#{path}", "--label", "b/#{path}", tmp_before, tmp_after], stderr_to_stdout: true) do
            {output, _} -> output
          end

        File.rm(tmp_before)
        File.rm(tmp_after)

        [result]
      end
    end)
    |> Enum.join("\n")
  end
end
