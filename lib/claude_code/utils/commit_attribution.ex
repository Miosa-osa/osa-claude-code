defmodule ClaudeCode.Utils.CommitAttribution do
  @moduledoc """
  Track Claude's contributions to git commits and add attribution trailers.

  Ported from: src/utils/commitAttribution.ts

  ## Overview

  When Claude edits files the module records the character-level contribution
  of each change. At commit time it computes an attribution summary and can
  add a `🤖 Generated with Claude Code` trailer (or a co-author line for
  internal repos where codenames are allowed in trailers).

  ## Attribution Calculation

  For each staged file:
    1. Compare the current content hash against the session baseline.
    2. If Claude tracked the modification, use the accumulated `claude_contribution` char count.
    3. If the file was modified but NOT tracked by Claude, attribute the diff
       size to the human.
    4. Deleted files use the deletion char count.

  Percent attribution = `claude_chars / (claude_chars + human_chars) * 100`.

  ## State

  `AttributionState` is a pure Elixir value (no processes). Callers manage
  state externally (e.g. in a `Session` GenServer).
  """

  require Logger

  alias ClaudeCode.Utils.Git

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type file_attribution_state :: %{
          content_hash: String.t(),
          claude_contribution: non_neg_integer(),
          mtime: non_neg_integer()
        }

  @type attribution_state :: %{
          file_states: %{String.t() => file_attribution_state()},
          session_baselines: %{String.t() => %{content_hash: String.t(), mtime: non_neg_integer()}},
          surface: String.t(),
          starting_head_sha: String.t() | nil,
          prompt_count: non_neg_integer(),
          prompt_count_at_last_commit: non_neg_integer(),
          permission_prompt_count: non_neg_integer(),
          permission_prompt_count_at_last_commit: non_neg_integer(),
          escape_count: non_neg_integer(),
          escape_count_at_last_commit: non_neg_integer()
        }

  @type file_attribution :: %{
          claude_chars: non_neg_integer(),
          human_chars: non_neg_integer(),
          percent: non_neg_integer(),
          surface: String.t()
        }

  @type attribution_summary :: %{
          claude_percent: non_neg_integer(),
          claude_chars: non_neg_integer(),
          human_chars: non_neg_integer(),
          surfaces: [String.t()]
        }

  @type attribution_data :: %{
          version: 1,
          summary: attribution_summary(),
          files: %{String.t() => file_attribution()},
          surface_breakdown: %{String.t() => %{claude_chars: non_neg_integer(), percent: non_neg_integer()}},
          excluded_generated: [String.t()],
          sessions: [String.t()]
        }

  # ---------------------------------------------------------------------------
  # State constructors
  # ---------------------------------------------------------------------------

  @doc """
  Create an empty attribution state for a new session.
  """
  @spec new(String.t()) :: attribution_state()
  def new(surface \\ "cli") do
    %{
      file_states: %{},
      session_baselines: %{},
      surface: surface,
      starting_head_sha: nil,
      prompt_count: 0,
      prompt_count_at_last_commit: 0,
      permission_prompt_count: 0,
      permission_prompt_count_at_last_commit: 0,
      escape_count: 0,
      escape_count_at_last_commit: 0
    }
  end

  # ---------------------------------------------------------------------------
  # File tracking
  # ---------------------------------------------------------------------------

  @doc """
  Track a file modification by Claude.

  `old_content` and `new_content` are the full file contents before and after
  the edit. Called after a Write/Edit tool completes.
  """
  @spec track_file_modification(
          attribution_state(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: attribution_state()
  def track_file_modification(state, file_path, old_content, new_content, mtime \\ 0) do
    normalized = normalize_file_path(file_path, state)
    mtime = if mtime == 0, do: System.system_time(:millisecond), else: mtime

    new_state =
      compute_file_modification_state(
        state.file_states,
        normalized,
        old_content,
        new_content,
        mtime
      )

    case new_state do
      nil ->
        state

      file_state ->
        Logger.debug(
          "[Attribution] Tracked #{file_state.claude_contribution} chars for #{normalized}"
        )

        put_in(state, [:file_states, normalized], file_state)
    end
  end

  @doc """
  Track a file creation by Claude.
  """
  @spec track_file_creation(attribution_state(), String.t(), String.t(), non_neg_integer()) ::
          attribution_state()
  def track_file_creation(state, file_path, content, mtime \\ 0) do
    track_file_modification(state, file_path, "", content, mtime)
  end

  @doc """
  Track a file deletion by Claude.
  """
  @spec track_file_deletion(attribution_state(), String.t(), String.t()) ::
          attribution_state()
  def track_file_deletion(state, file_path, old_content) do
    normalized = normalize_file_path(file_path, state)
    existing = Map.get(state.file_states, normalized)
    existing_contribution = if existing, do: existing.claude_contribution, else: 0
    deleted_chars = String.length(old_content)

    file_state = %{
      content_hash: "",
      claude_contribution: existing_contribution + deleted_chars,
      mtime: System.system_time(:millisecond)
    }

    Logger.debug(
      "[Attribution] Tracked deletion of #{normalized} (#{deleted_chars} chars removed)"
    )

    put_in(state, [:file_states, normalized], file_state)
  end

  @doc """
  Increment the prompt count and return the updated state.
  """
  @spec increment_prompt_count(attribution_state()) :: attribution_state()
  def increment_prompt_count(state) do
    %{state | prompt_count: state.prompt_count + 1}
  end

  # ---------------------------------------------------------------------------
  # Commit attribution
  # ---------------------------------------------------------------------------

  @doc """
  Calculate the attribution data for staged files.

  Reads staged files from git, computes attribution, and returns
  `{:ok, attribution_data()}`.
  """
  @spec calculate_commit_attribution(
          [attribution_state()],
          [String.t()],
          String.t()
        ) :: {:ok, attribution_data()} | {:error, term()}
  def calculate_commit_attribution(states, staged_files, cwd) do
    session_id = session_id_for_cwd(cwd)

    # Merge file states from all sessions
    {merged_file_states, merged_baselines, surfaces} = merge_states(states)

    results =
      staged_files
      |> Enum.map(fn file ->
        process_staged_file(file, merged_file_states, merged_baselines, states, cwd)
      end)
      |> Enum.reject(&is_nil/1)

    {files, excluded_generated} =
      Enum.split_with(results, fn r -> r.type == :file end)

    total_claude = Enum.sum(Enum.map(files, & &1.claude_chars))
    total_human = Enum.sum(Enum.map(files, & &1.human_chars))
    total_chars = total_claude + total_human
    claude_percent = if total_chars > 0, do: round(total_claude / total_chars * 100), else: 0

    files_map =
      Map.new(files, fn r ->
        {r.file,
         %{
           claude_chars: r.claude_chars,
           human_chars: r.human_chars,
           percent: r.percent,
           surface: r.surface
         }}
      end)

    surface_counts =
      Enum.reduce(files, %{}, fn r, acc ->
        Map.update(acc, r.surface, r.claude_chars, &(&1 + r.claude_chars))
      end)

    surface_breakdown =
      Map.new(surface_counts, fn {surface, chars} ->
        pct = if total_chars > 0, do: round(chars / total_chars * 100), else: 0
        {surface, %{claude_chars: chars, percent: pct}}
      end)

    data = %{
      version: 1,
      summary: %{
        claude_percent: claude_percent,
        claude_chars: total_claude,
        human_chars: total_human,
        surfaces: MapSet.to_list(surfaces)
      },
      files: files_map,
      surface_breakdown: surface_breakdown,
      excluded_generated: Enum.map(excluded_generated, & &1.file),
      sessions: [session_id]
    }

    {:ok, data}
  end

  @doc """
  Format the attribution co-author trailer line.

  For external/public repos uses a generic "Claude Code" model name.
  For internal repos the specific model string may be used.
  """
  @spec format_attribution_trailer(String.t(), boolean()) :: String.t()
  def format_attribution_trailer(model_name, _is_internal \\ false) do
    # Always use public model name to prevent internal codename leaks.
    public_name = sanitize_model_name(model_name)

    "Co-authored-by: #{public_name} <noreply@anthropic.com>"
  end

  @doc """
  Sanitize a model name to its public equivalent.
  """
  @spec sanitize_model_name(String.t()) :: String.t()
  def sanitize_model_name(name) when is_binary(name) do
    cond do
      String.contains?(name, "opus-4") -> "claude-opus-4"
      String.contains?(name, "sonnet-4") -> "claude-sonnet-4"
      String.contains?(name, "haiku-4") -> "claude-haiku-4"
      String.contains?(name, "sonnet-3-7") -> "claude-sonnet-3-7"
      String.contains?(name, "sonnet-3-5") -> "claude-sonnet-3-5"
      String.contains?(name, "haiku-3-5") -> "claude-haiku-3-5"
      String.contains?(name, "opus-3") -> "claude-opus-3"
      true -> "claude"
    end
  end

  @doc """
  Compute the SHA-256 hash of file content.
  """
  @spec compute_content_hash(String.t()) :: String.t()
  def compute_content_hash(content) when is_binary(content) do
    :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
  end

  @doc """
  Get the staged files from git.
  """
  @spec get_staged_files(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def get_staged_files(cwd) do
    Git.get_staged_files(cwd)
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  @spec compute_file_modification_state(
          %{String.t() => file_attribution_state()},
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: file_attribution_state() | nil
  defp compute_file_modification_state(existing_file_states, normalized_path, old_content, new_content, mtime) do
    try do
      claude_contribution =
        cond do
          old_content == "" or new_content == "" ->
            # New file or full deletion
            max(String.length(old_content), String.length(new_content))

          true ->
            # Find the changed region via common prefix/suffix matching
            old_len = String.length(old_content)
            new_len = String.length(new_content)
            min_len = min(old_len, new_len)

            old_chars = String.graphemes(old_content)
            new_chars = String.graphemes(new_content)

            prefix_end =
              0..(min_len - 1)
              |> Enum.take_while(fn i ->
                Enum.at(old_chars, i) == Enum.at(new_chars, i)
              end)
              |> length()

            suffix_len =
              0..(min_len - prefix_end - 1)
              |> Enum.take_while(fn i ->
                Enum.at(old_chars, old_len - 1 - i) == Enum.at(new_chars, new_len - 1 - i)
              end)
              |> length()

            old_changed_len = old_len - prefix_end - suffix_len
            new_changed_len = new_len - prefix_end - suffix_len
            max(old_changed_len, new_changed_len)
        end

      existing = Map.get(existing_file_states, normalized_path)
      existing_contribution = if existing, do: existing.claude_contribution, else: 0

      %{
        content_hash: compute_content_hash(new_content),
        claude_contribution: existing_contribution + claude_contribution,
        mtime: mtime
      }
    rescue
      e ->
        Logger.error("[Attribution] Failed to compute file modification state: #{Exception.message(e)}")
        nil
    end
  end

  @spec normalize_file_path(String.t(), attribution_state()) :: String.t()
  defp normalize_file_path(file_path, state) do
    repo_root =
      case state do
        %{starting_head_sha: _} ->
          # Try to find git root from cwd
          cwd = System.get_env("PWD") || File.cwd!()

          case Git.find_git_root(cwd) do
            {:ok, root} -> root
            _ -> cwd
          end

        _ ->
          File.cwd!()
      end

    abs = Path.expand(file_path)
    expanded_root = Path.expand(repo_root)

    if String.starts_with?(abs, expanded_root <> "/") do
      Path.relative_to(abs, expanded_root)
    else
      abs
    end
  end

  @spec merge_states([attribution_state()]) ::
          {%{String.t() => file_attribution_state()},
           %{String.t() => map()},
           MapSet.t(String.t())}
  defp merge_states(states) do
    Enum.reduce(states, {%{}, %{}, MapSet.new()}, fn state, {file_states, baselines, surfs} ->
      new_surfs = MapSet.put(surfs, state.surface)

      new_baselines =
        Enum.reduce(state.session_baselines, baselines, fn {path, baseline}, acc ->
          if Map.has_key?(acc, path), do: acc, else: Map.put(acc, path, baseline)
        end)

      new_file_states =
        Enum.reduce(state.file_states, file_states, fn {path, fs}, acc ->
          case Map.get(acc, path) do
            nil ->
              Map.put(acc, path, fs)

            existing ->
              Map.put(acc, path, %{
                existing
                | claude_contribution: existing.claude_contribution + fs.claude_contribution
              })
          end
        end)

      {new_file_states, new_baselines, new_surfs}
    end)
  end

  @spec process_staged_file(
          String.t(),
          %{String.t() => file_attribution_state()},
          %{String.t() => map()},
          [attribution_state()],
          String.t()
        ) :: map() | nil
  defp process_staged_file(file, merged_file_states, merged_baselines, states, cwd) do
    file_state = Map.get(merged_file_states, file)
    baseline = Map.get(merged_baselines, file)
    surface = if states != [], do: hd(states).surface, else: "cli"

    abs_path = Path.join(cwd, file)
    deleted = not File.exists?(abs_path)

    {claude_chars, human_chars} =
      cond do
        deleted ->
          if file_state do
            {file_state.claude_contribution, 0}
          else
            diff_size = get_git_diff_size(file, cwd)
            {0, max(diff_size, 100)}
          end

        file_state ->
          {file_state.claude_contribution, 0}

        baseline ->
          diff_size = get_git_diff_size(file, cwd)
          size = file_size_or_diff(abs_path, diff_size)
          {0, size}

        true ->
          size = file_size_bytes(abs_path)
          {0, size}
      end

    claude_chars = max(0, claude_chars)
    human_chars = max(0, human_chars)
    total = claude_chars + human_chars
    percent = if total > 0, do: round(claude_chars / total * 100), else: 0

    %{
      type: :file,
      file: file,
      claude_chars: claude_chars,
      human_chars: human_chars,
      percent: percent,
      surface: surface
    }
  rescue
    _ -> nil
  end

  @spec get_git_diff_size(String.t(), String.t()) :: non_neg_integer()
  defp get_git_diff_size(file, cwd) do
    case Git.run_git(["diff", "--cached", "--stat", "--", file], cwd: cwd) do
      {:ok, output} ->
        case Regex.run(~r/(\d+) insertions?\(\+\)/, output) do
          [_, n] -> String.to_integer(n) * 40
          _ -> 0
        end

      _ ->
        0
    end
  end

  @spec file_size_or_diff(String.t(), non_neg_integer()) :: non_neg_integer()
  defp file_size_or_diff(path, diff_size) do
    if diff_size > 0, do: diff_size, else: file_size_bytes(path)
  end

  @spec file_size_bytes(String.t()) :: non_neg_integer()
  defp file_size_bytes(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  @spec session_id_for_cwd(String.t()) :: String.t()
  defp session_id_for_cwd(_cwd) do
    # In practice the caller passes the session ID; this is a fallback.
    System.get_env("CLAUDE_SESSION_ID") ||
      (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
  end
end
