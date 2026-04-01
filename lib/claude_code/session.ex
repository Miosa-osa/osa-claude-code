defmodule ClaudeCode.Session do
  @moduledoc """
  Session GenServer.

  Each active session is an independent supervised process. Sessions own
  the conversation history, configuration, and cost accounting for one
  interaction context (a single REPL session or one-shot query).

  Ported from: src/main.tsx (session lifecycle), src/utils/sessionStorage.ts
  (session persistence model).

  Public API
  ----------
    start/1   — start a new session with a config map
    resume/2  — reload a previous session from storage by session_id
    send_message/2 — queue a user message; returns the assistant response
    get_messages/1 — return full conversation history
    stop/1    — graceful shutdown; flushes session to disk

  GenServer state
  ---------------
    session_id       — UUID string, stable across resume
    config           — session_config map (model, cwd, permission_mode, …)
    messages         — list of ClaudeCode.Types.message() in chronological order
    cost             — accumulated token usage as ClaudeCode.Types.usage()
    working_directory — filesystem cwd for tool execution context
    created_at       — DateTime when session was first started
    title            — optional display title (set by /rename or auto-generated)
  """

  use GenServer, restart: :temporary

  require Logger

  alias ClaudeCode.Utils.SessionStorage
  alias ClaudeCode.Utils.Messages

  @type session_config :: map()

  @type state :: %{
          session_id: String.t(),
          config: session_config(),
          messages: [map()],
          cost: map(),
          working_directory: String.t(),
          created_at: DateTime.t(),
          title: String.t() | nil
        }

  # Token budget: 8 096 is safe across all current Anthropic models.
  @default_max_tokens 8_096

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Start a new session under Session.Supervisor.

  The returned pid is the session handle for all subsequent calls.
  """
  @spec start(session_config()) :: {:ok, pid()} | {:error, term()}
  def start(config) do
    session_id = Map.get(config, :session_id) || generate_session_id()

    DynamicSupervisor.start_child(
      ClaudeCode.Session.Supervisor,
      {__MODULE__, {session_id, config}}
    )
  end

  @doc """
  Reload a past session from storage and return a running pid.

  Options:
    fork: boolean — when true, a new session_id is minted so the resumed
          conversation branches off without overwriting the source transcript.
  """
  @spec resume(String.t(), keyword()) :: {:ok, pid()} | {:error, :not_found | term()}
  def resume(session_id, opts \\ []) do
    fork = Keyword.get(opts, :fork, false)

    case SessionStorage.load_session(session_id) do
      {:ok, saved} ->
        effective_id = if fork, do: generate_session_id(), else: session_id
        config = Map.merge(saved.config, %{session_id: effective_id, persist_session: true})

        DynamicSupervisor.start_child(
          ClaudeCode.Session.Supervisor,
          {__MODULE__, {effective_id, config, saved.messages}}
        )

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Send a user message and block until the assistant reply arrives.

  Returns `{:ok, assistant_message}` where assistant_message is a map with
  at minimum `%{role: :assistant, content: [...]}`.
  """
  @spec send_message(pid(), String.t()) :: {:ok, map()} | {:error, term()}
  def send_message(pid, text) when is_binary(text) do
    GenServer.call(pid, {:send_message, text}, :timer.minutes(5))
  end

  @doc """
  Return the full conversation history as a list of message maps.
  """
  @spec get_messages(pid()) :: [map()]
  def get_messages(pid) do
    GenServer.call(pid, :get_messages)
  end

  @doc """
  Stop the session. Flushes the transcript to disk if persistence is enabled.
  """
  @spec stop(pid()) :: :ok
  def stop(pid) do
    GenServer.stop(pid, :normal)
  end

  @doc """
  Rename this session (shown in /resume picker).
  """
  @spec rename(pid(), String.t()) :: :ok
  def rename(pid, title) do
    GenServer.cast(pid, {:rename, title})
  end

  # ── GenServer callbacks ────────────────────────────────────────────────

  @impl true
  def init({session_id, config}) do
    state = %{
      session_id: session_id,
      config: config,
      messages: [],
      cost: initial_cost(),
      working_directory: Map.get(config, :working_directory, File.cwd!()),
      created_at: DateTime.utc_now(),
      title: Map.get(config, :name)
    }

    register_session(session_id)
    {:ok, state}
  end

  def init({session_id, config, prior_messages}) do
    state = %{
      session_id: session_id,
      config: config,
      messages: prior_messages,
      cost: initial_cost(),
      working_directory: Map.get(config, :working_directory, File.cwd!()),
      created_at: DateTime.utc_now(),
      title: Map.get(config, :name)
    }

    register_session(session_id)
    {:ok, state}
  end

  @impl true
  def handle_call({:send_message, text}, _from, state) do
    user_msg = Messages.create_user_message(text)
    messages = state.messages ++ [user_msg]

    case call_api(messages, state.config, state.working_directory) do
      {:ok, assistant_msg, usage} ->
        updated_messages = messages ++ [assistant_msg]
        updated_cost = accumulate_cost(state.cost, usage)
        new_state = %{state | messages: updated_messages, cost: updated_cost}
        {:reply, {:ok, assistant_msg}, new_state}

      {:error, reason} ->
        new_state = %{state | messages: messages}
        {:reply, {:error, reason}, new_state}
    end
  end

  @impl true
  def handle_call(:get_messages, _from, state) do
    {:reply, state.messages, state}
  end

  @impl true
  def handle_cast({:rename, title}, state) do
    {:noreply, %{state | title: title}}
  end

  @impl true
  def terminate(_reason, state) do
    if state.config[:persist_session] != false do
      flush_to_storage(state)
    end

    :ok
  end

  # ── Internal helpers ───────────────────────────────────────────────────

  defp call_api(messages, config, working_directory) do
    api_messages = Messages.normalize_messages_for_api(messages)
    model = config[:model] || "claude-sonnet-4-6"
    max_tokens = config[:max_tokens] || @default_max_tokens
    system_prompt = build_system_prompt(config)

    request = %{
      model: model,
      max_tokens: max_tokens,
      messages: api_messages,
      system: system_prompt
    }

    ClaudeCode.Query.run(request, working_directory: working_directory)
  end

  defp build_system_prompt(config) do
    base = Map.get(config, :system_prompt, default_system_prompt())

    case Map.get(config, :append_system_prompt) do
      nil -> base
      append -> base <> "\n\n" <> append
    end
  end

  defp default_system_prompt do
    """
    You are Claude Code, an AI coding assistant. You help users with programming
    tasks, code review, debugging, and software architecture. Be concise and
    precise. When writing code, follow the conventions of the project.
    """
    |> String.trim()
  end

  defp flush_to_storage(state) do
    meta = %{
      session_id: state.session_id,
      config: state.config,
      messages: state.messages,
      cost: state.cost,
      working_directory: state.working_directory,
      created_at: state.created_at,
      title: state.title,
      last_updated: DateTime.utc_now()
    }

    case SessionStorage.save_session(meta) do
      :ok ->
        Logger.debug("Session #{state.session_id} flushed to storage")

      {:error, reason} ->
        Logger.warning("Failed to flush session #{state.session_id}: #{inspect(reason)}")
    end
  end

  defp register_session(session_id) do
    Registry.register(ClaudeCode.SessionRegistry, session_id, self())
  end

  defp generate_session_id do
    UUID.uuid4()
  rescue
    # UUID library may not be available — fall back to a crypto-based UUID v4
    _ -> generate_uuid_v4()
  end

  defp generate_uuid_v4 do
    <<a::32, b::16, _::4, c::12, _::2, d::30, e::32>> = :crypto.strong_rand_bytes(16)
    # Set version (4) and variant (10xx)
    :io_lib.format(
      "~8.16.0b-~4.16.0b-4~3.16.0b-~2.16.0b~2.16.0b-~8.16.0b~4.16.0b",
      [a, b, c, div(d, 0x40000000) + 0x80, rem(d, 0x40000000), e, 0]
    )
    |> IO.iodata_to_binary()
  end

  defp initial_cost do
    %{
      input_tokens: 0,
      output_tokens: 0,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 0
    }
  end

  defp accumulate_cost(cost, nil), do: cost

  defp accumulate_cost(cost, usage) do
    %{
      input_tokens: cost.input_tokens + (usage[:input_tokens] || 0),
      output_tokens: cost.output_tokens + (usage[:output_tokens] || 0),
      cache_creation_input_tokens:
        cost.cache_creation_input_tokens + (usage[:cache_creation_input_tokens] || 0),
      cache_read_input_tokens:
        cost.cache_read_input_tokens + (usage[:cache_read_input_tokens] || 0)
    }
  end
end
