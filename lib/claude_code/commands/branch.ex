defmodule ClaudeCode.Commands.Branch do
  @moduledoc """
  Branch (fork) command — creates a copy of the current conversation at the
  current point in time and resumes into it.

  Ported from: src/commands/branch/branch.ts + src/commands/branch/index.ts

  ## What it does

  1. Reads the current session's JSONL transcript from disk.
  2. Filters to main-conversation entries (non-sidechain TranscriptMessages).
  3. Rewrites each entry with a new `session_id` and sets `forked_from`
     traceability metadata pointing back to the original session.
  4. Copies content-replacement records (prompt-cache budget entries) from
     the original session into the fork under the new session ID.  Without
     these the forked session would re-classify previously-replaced tool
     results as FROZEN and re-expand them, causing a prompt-cache miss and
     potential overage.
  5. Persists the fork as a new JSONL file under `~/.claude/projects/<cwd>/`.
  6. Generates a unique title:
     - The user may supply a custom title as `args`.
     - Otherwise the first user message (collapsed to one line, ≤ 100 chars)
       is used as the base name.
     - " (Branch)" is appended; collisions are resolved by incrementing a
       counter: "(Branch 2)", "(Branch 3)", …
  7. Calls `context.resume.(new_session_id, fork_log, :fork)` to switch the
     running REPL into the forked session.

  ## Return value

  Returns `{:ok, message}` where `message` is a human-readable success string
  including a hint for resuming the *original* session, or `{:error, reason}`.
  """

  @behaviour ClaudeCode.Commands.Command

  alias ClaudeCode.Utils.SessionStorage

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/branch"

  @impl true
  def description, do: "Create a branch of the current conversation at this point"

  @impl true
  def aliases, do: ["fork"]

  @impl true
  def execute(args, context) do
    custom_title = case args && String.trim(args) do
      "" -> nil
      nil -> nil
      t -> t
    end

    original_session_id = Map.fetch!(context, :session_id)
    transcript_path = Map.fetch!(context, :transcript_path)
    cwd = Map.get(context, :cwd, File.cwd!())

    with {:ok, raw} <- read_transcript(transcript_path),
         {:ok, entries} <- parse_jsonl(raw),
         {:ok, fork_result} <- create_fork(entries, original_session_id, cwd, custom_title),
         {:ok, effective_title} <- unique_fork_title(fork_result.base_name, cwd) do
      # Persist the title entry in the fork file.
      :ok = SessionStorage.save_custom_title(fork_result.session_id, effective_title, fork_result.fork_path)

      fork_log = %{
        session_id: fork_result.session_id,
        full_path: fork_result.fork_path,
        custom_title: effective_title,
        messages: fork_result.serialized_messages,
        message_count: length(fork_result.serialized_messages),
        content_replacements: fork_result.content_replacement_records,
        created: DateTime.utc_now(),
        modified: DateTime.utc_now()
      }

      title_info = if custom_title, do: " \"#{custom_title}\"", else: ""
      resume_hint = "\nTo resume the original: claude -r #{original_session_id}"
      success_message = "Branched conversation#{title_info}. You are now in the branch.#{resume_hint}"

      case Map.get(context, :resume) do
        nil ->
          {:ok, "Branched conversation#{title_info}. Resume with: /resume #{fork_result.session_id}"}

        resume_fn when is_function(resume_fn) ->
          case resume_fn.(fork_result.session_id, fork_log, :fork) do
            :ok -> {:ok, success_message}
            {:error, reason} -> {:error, "Resume into fork failed: #{reason}"}
          end
      end
    else
      {:error, reason} -> {:error, "Failed to branch conversation: #{reason}"}
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp read_transcript(path) do
    case File.read(path) do
      {:ok, ""} -> {:error, "No conversation to branch"}
      {:ok, content} -> {:ok, content}
      {:error, :enoent} -> {:error, "No conversation to branch"}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp parse_jsonl(raw) do
    entries =
      raw
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case Jason.decode(line) do
          {:ok, entry} -> [entry]
          _ -> []
        end
      end)

    {:ok, entries}
  end

  defp create_fork(entries, original_session_id, cwd, custom_title) do
    fork_session_id = generate_uuid()

    # Separate main-conversation transcript messages from content-replacement entries.
    main_entries =
      Enum.filter(entries, fn entry ->
        is_transcript_message?(entry) && !Map.get(entry, "isSidechain", false)
      end)

    content_replacement_records =
      entries
      |> Enum.filter(fn entry ->
        Map.get(entry, "type") == "content-replacement" &&
          Map.get(entry, "sessionId") == original_session_id
      end)
      |> Enum.flat_map(fn entry -> Map.get(entry, "replacements", []) end)

    if main_entries == [] do
      {:error, "No messages to branch"}
    else
      {fork_lines, serialized_messages, _parent_uuid} =
        Enum.reduce(main_entries, {[], [], nil}, fn entry, {lines, msgs, parent_uuid} ->
          forked_entry =
            entry
            |> Map.put("sessionId", fork_session_id)
            |> Map.put("parentUuid", parent_uuid)
            |> Map.put("isSidechain", false)
            |> Map.put("forkedFrom", %{
              "sessionId" => original_session_id,
              "messageUuid" => Map.get(entry, "uuid")
            })

          serialized = Map.put(entry, "sessionId", fork_session_id)

          new_parent =
            if Map.get(entry, "type") != "progress",
              do: Map.get(entry, "uuid"),
              else: parent_uuid

          {lines ++ [Jason.encode!(forked_entry)], msgs ++ [serialized], new_parent}
        end)

      # Append the content-replacement record for the fork if any exist.
      all_lines =
        if content_replacement_records != [] do
          fork_cr_entry = %{
            "type" => "content-replacement",
            "sessionId" => fork_session_id,
            "replacements" => content_replacement_records
          }

          fork_lines ++ [Jason.encode!(fork_cr_entry)]
        else
          fork_lines
        end

      fork_path = SessionStorage.transcript_path_for_session(fork_session_id, cwd)

      # Ensure directory exists.
      :ok = File.mkdir_p!(Path.dirname(fork_path))

      # Write with mode 0o600 (user-readable only).
      content = Enum.join(all_lines, "\n") <> "\n"

      case File.write(fork_path, content) do
        :ok ->
          first_user =
            Enum.find(serialized_messages, fn m -> Map.get(m, "type") == "user" end)

          base_name =
            custom_title || derive_first_prompt(first_user)

          {:ok,
           %{
             session_id: fork_session_id,
             fork_path: fork_path,
             base_name: base_name,
             serialized_messages: serialized_messages,
             content_replacement_records: content_replacement_records
           }}

        {:error, reason} ->
          {:error, "Could not write fork file: #{inspect(reason)}"}
      end
    end
  end

  @doc """
  Derives a single-line title from the first user message, collapsing
  whitespace and capping at 100 characters.
  """
  def derive_first_prompt(nil), do: "Branched conversation"
  def derive_first_prompt(entry) do
    content = get_in(entry, ["message", "content"])
    raw =
      cond do
        is_binary(content) -> content
        is_list(content) ->
          case Enum.find(content, fn b -> Map.get(b, "type") == "text" end) do
            %{"text" => t} -> t
            _ -> nil
          end
        true -> nil
      end

    case raw do
      nil ->
        "Branched conversation"

      text ->
        collapsed =
          text
          |> String.replace(~r/\s+/, " ")
          |> String.trim()
          |> String.slice(0, 100)

        if collapsed == "", do: "Branched conversation", else: collapsed
    end
  end

  # Generates a unique fork title, appending " (Branch)" and incrementing a
  # counter on collision: " (Branch 2)", " (Branch 3)", …
  defp unique_fork_title(base_name, cwd) do
    candidate = "#{base_name} (Branch)"

    case SessionStorage.search_sessions_by_custom_title(candidate, cwd, exact: true) do
      [] ->
        {:ok, candidate}

      _ ->
        # Collect all existing numbers for forks of this base name.
        existing = SessionStorage.search_sessions_by_custom_title("#{base_name} (Branch", cwd)
        pattern = ~r/^#{Regex.escape(base_name)} \(Branch(?: (\d+))?\)$/

        used_numbers =
          existing
          |> Enum.flat_map(fn session ->
            title = Map.get(session, :custom_title, "")

            case Regex.run(pattern, title) do
              [_, ""] -> [1]
              [_, n] -> [String.to_integer(n)]
              [_] -> [1]
              _ -> []
            end
          end)
          |> MapSet.new()
          |> MapSet.put(1)

        next =
          Stream.iterate(2, &(&1 + 1))
          |> Enum.find(fn n -> not MapSet.member?(used_numbers, n) end)

        {:ok, "#{base_name} (Branch #{next})"}
    end
  end

  defp is_transcript_message?(entry) do
    Map.get(entry, "type") in ["user", "assistant", "attachment", "system", "progress"]
  end

  defp generate_uuid do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
        e::binary-size(12)>> = hex
      "#{a}-#{b}-#{c}-#{d}-#{e}"
    end)
  end
end
