defmodule ClaudeCode.Features.MemoryExtraction do
  @moduledoc """
  Post-query memory extraction — spawn a forked lightweight agent after each
  completed query turn to identify and persist durable facts from the session.

  Implements the `EXTRACT_MEMORIES` feature flag.

  ## Design

  After every complete query turn (stop_reason = `:end_turn`, no outstanding
  tool calls), this module optionally spawns a background `Agent.Server` that:

  1. Reviews the `N` new messages since the last extraction cursor
  2. Identifies durable facts worth persisting (user preferences, project
     decisions, recurring patterns, reference information)
  3. Writes them to the auto-memory directory using the same format as
     `ClaudeCode.Services.ExtractMemories`

  The agent runs with the same model as the parent session but at reduced
  budget (it should not spend heavily on memory extraction).  It is spawned
  with `:bypass_permissions` so it can write to the memory directory without
  interactive approval.

  ## Mutual exclusion

  If the main agent already wrote to the memory directory during its turn (e.g.
  via explicit `Write` tool calls) the extraction agent skips that range to
  avoid double-writes.  This is detected by `ExtractMemories.has_memory_writes_since?/3`.

  ## Cursor tracking

  A per-session cursor UUID is maintained.  After a successful extraction run
  the cursor advances to the UUID of the last message in the current batch.
  This prevents re-processing the same messages on the next extraction pass.

  The cursor is owned by the caller (typically the query engine or session
  process) and must be threaded through calls to this module:

      %{cursor_uuid: nil, last_extraction_agent_id: nil}

      # After each end_turn:
      {:ok, new_cursor} = MemoryExtraction.maybe_extract(messages, session, opts)

  ## Guard

  All functions return quickly (`{:skip, reason}`) when:
  - The `extract_memories` flag is disabled
  - Memory is disabled for the session
  - No new messages since the last cursor
  - The main agent already handled memory writes in this range
  """

  alias ClaudeCode.Agent.Server, as: AgentServer
  alias ClaudeCode.Features.Flags
  alias ClaudeCode.Memory.Memdir
  alias ClaudeCode.Services.API.Auth
  alias ClaudeCode.Services.ExtractMemories

  require Logger

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type session_opts :: %{
          required(:project_root) => String.t(),
          optional(:model) => String.t(),
          optional(:auth) => Auth.t(),
          optional(:cursor_uuid) => String.t() | nil,
          optional(:team_memory_enabled) => boolean(),
          optional(:team_dir) => String.t() | nil,
          optional(:skip_index) => boolean()
        }

  @type extract_result ::
          {:ok, new_cursor_uuid :: String.t() | nil}
          | {:skip, reason :: atom()}
          | {:error, term()}

  # Minimum new messages before triggering extraction (avoid noise from tiny turns).
  @min_messages_to_extract 3

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Conditionally spawn the memory extraction agent after a completed query turn.

  Returns `{:ok, new_cursor_uuid}` when extraction was launched (the agent runs
  in the background), or `{:skip, reason}` when it was skipped.

  The returned `new_cursor_uuid` is the UUID of the last message in the current
  batch.  Pass it as `cursor_uuid` in the next call to advance the cursor.
  When skipped, the caller should keep the previous cursor unchanged.

  ## Parameters

  - `messages` — the full message list for the current session
  - `last_message_uuid` — UUID of the last message in this turn (the new cursor
    value to record on success); pass nil to use the last message's UUID
  - `opts` — `session_opts` map
  """
  @spec maybe_extract(list(), String.t() | nil, session_opts()) :: extract_result()
  def maybe_extract(messages, last_message_uuid \\ nil, opts) do
    with :ok <- check_flag(),
         :ok <- check_memory_enabled() do
      do_extract(messages, last_message_uuid, opts)
    end
  end

  @doc """
  Build the extraction prompt text for a given session state.

  Delegates to `ExtractMemories.build_extract_auto_only_prompt/3` or the
  combined variant depending on `opts.team_memory_enabled`.

  Exposed for testing and for callers that want to inspect the prompt before
  spawning the agent.
  """
  @spec build_prompt(non_neg_integer(), String.t(), session_opts()) :: String.t()
  def build_prompt(new_message_count, existing_memories, opts) do
    skip_index = Map.get(opts, :skip_index, false)
    team_enabled = Map.get(opts, :team_memory_enabled, false)

    if team_enabled do
      ExtractMemories.build_extract_combined_prompt(new_message_count, existing_memories, skip_index)
    else
      ExtractMemories.build_extract_auto_only_prompt(new_message_count, existing_memories, skip_index)
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp check_flag do
    if Flags.enabled?(:extract_memories) do
      :ok
    else
      {:skip, :flag_disabled}
    end
  end

  defp check_memory_enabled do
    if System.get_env("CLAUDE_CODE_DISABLE_AUTO_MEMORY") in ["1", "true", "yes"] do
      {:skip, :memory_disabled}
    else
      :ok
    end
  end

  defp do_extract(messages, last_message_uuid, opts) do
    project_root = Map.fetch!(opts, :project_root)
    cursor_uuid = Map.get(opts, :cursor_uuid)
    memory_dir = Memdir.auto_mem_path(project_root)

    new_count =
      ExtractMemories.count_model_visible_messages_since(messages, cursor_uuid)

    cond do
      new_count < @min_messages_to_extract ->
        {:skip, :not_enough_new_messages}

      ExtractMemories.has_memory_writes_since?(messages, cursor_uuid, memory_dir) ->
        # The main agent already wrote to memory in this range; advance cursor
        # without extracting to avoid double-writing.
        new_cursor = last_message_uuid || last_uuid(messages)
        Logger.debug("[MemoryExtraction] skipping — main agent already wrote to memory dir")
        {:ok, new_cursor}

      true ->
        spawn_extraction_agent(messages, new_count, last_message_uuid, memory_dir, opts)
    end
  end

  defp spawn_extraction_agent(messages, new_count, last_message_uuid, memory_dir, opts) do
    project_root = Map.fetch!(opts, :project_root)
    auth = Map.get(opts, :auth) || Auth.from_env()
    model = Map.get(opts, :model)

    existing_memories = ExtractMemories.build_memory_manifest(memory_dir)
    prompt = build_prompt(new_count, existing_memories, opts)

    agent_id = generate_id()

    # The extraction agent needs restricted tool access — only read + write
    # within the memory directory.  We communicate this restriction via the
    # append_system_prompt rather than filtering the tool list, since tool
    # filtering is handled by the engine, not this layer.
    write_restriction =
      "IMPORTANT: You may ONLY write files inside `#{memory_dir}`. " <>
        "All Write and Edit operations outside that directory will be denied. " <>
        "Do not run `rm`, `git`, `npm`, or any other mutating commands."

    agent_config = %{
      agent_id: agent_id,
      prompt: prompt,
      description: "Extract session memories",
      model: model,
      permission_mode: :bypass_permissions,
      working_directory: project_root,
      caller: nil,
      parent_context: %{
        options: %{
          auth: auth,
          model: model || "claude-haiku-4-5",
          append_system_prompt: write_restriction
        }
      },
      run_in_background: true,
      agent_type: "memory_extraction"
    }

    case DynamicSupervisor.start_child(
           ClaudeCode.Agent.Supervisor,
           {AgentServer, agent_config}
         ) do
      {:ok, _pid} ->
        new_cursor = last_message_uuid || last_uuid(messages)

        Logger.debug(
          "[MemoryExtraction] spawned agent_id=#{agent_id} " <>
            "new_messages=#{new_count} memory_dir=#{memory_dir}"
        )

        {:ok, new_cursor}

      {:error, reason} ->
        Logger.warning("[MemoryExtraction] spawn failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Return the UUID of the last model-visible message, or nil.
  defp last_uuid(messages) do
    messages
    |> Enum.filter(fn m -> Map.get(m, :type) in [:user, :assistant] end)
    |> List.last()
    |> case do
      nil -> nil
      msg -> Map.get(msg, :uuid)
    end
  end

  defp generate_id do
    :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
  end
end
