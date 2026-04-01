defmodule ClaudeCode.Bridge.SessionRunner do
  @moduledoc """
  Runs a claude_code session on behalf of the bridge.

  Spawns a child `claude` process with the appropriate SDK/CCR flags,
  reads NDJSON from its stdout to track session activity and detect
  permission requests, captures stderr for error diagnostics, and
  provides `kill/1` and `force_kill/1` for lifecycle management.

  ## Child process protocol

  The child receives stdin in stream-json format (NDJSON) and emits
  NDJSON on stdout. Lines on stdout are:

  - `{"type":"assistant",...}` — model response with tool_use or text blocks
  - `{"type":"result","subtype":"success"|...}` — session completion
  - `{"type":"user",...}` — replayed user messages (title extraction only)
  - `{"type":"control_request","request":{"subtype":"can_use_tool",...}}`
    — permission request that must be forwarded to the server

  ## Token refresh

  When the session-ingress token is about to expire, the bridge sends a
  `{"type":"update_environment_variables","variables":{"CLAUDE_CODE_SESSION_ACCESS_TOKEN":"<new>"}}\\n`
  line to the child's stdin. The child updates its env without restarting.

  ## Activity ring buffer

  The runner maintains a ring buffer of the last 10 `SessionActivity`
  entries for display in the bridge status UI.
  """

  use GenServer

  require Logger

  alias ClaudeCode.Bridge.Messaging

  @max_activities 10
  @max_stderr_lines 10

  # ---------------------------------------------------------------------------
  # Types
  # ---------------------------------------------------------------------------

  @type session_done_status :: :completed | :failed | :interrupted

  @type session_activity :: %{
          type: :tool_start | :text | :result | :error,
          summary: String.t(),
          timestamp: integer()
        }

  @type spawn_opts :: %{
          required(:session_id) => String.t(),
          required(:sdk_url) => String.t(),
          required(:access_token) => String.t(),
          optional(:verbose) => boolean(),
          optional(:debug_file) => String.t(),
          optional(:permission_mode) => String.t(),
          optional(:use_ccr_v2) => boolean(),
          optional(:worker_epoch) => integer(),
          optional(:on_first_user_message) => (String.t() -> any()),
          optional(:on_permission_request) => (String.t(), map(), String.t() -> any()),
          optional(:on_activity) => (String.t(), session_activity() -> any())
        }

  @tool_verbs %{
    "Read" => "Reading",
    "Write" => "Writing",
    "Edit" => "Editing",
    "MultiEdit" => "Editing",
    "Bash" => "Running",
    "Glob" => "Searching",
    "Grep" => "Searching",
    "WebFetch" => "Fetching",
    "WebSearch" => "Searching",
    "Task" => "Running task",
    "FileReadTool" => "Reading",
    "FileWriteTool" => "Writing",
    "FileEditTool" => "Editing",
    "GlobTool" => "Searching",
    "GrepTool" => "Searching",
    "BashTool" => "Running",
    "NotebookEditTool" => "Editing notebook",
    "LSP" => "LSP"
  }

  defstruct [
    :session_id,
    :port,
    :opts,
    :done_ref,
    :done_notifier,
    activities: [],
    current_activity: nil,
    last_stderr: [],
    access_token: nil,
    sigkill_sent: false,
    first_user_message_seen: false
  ]

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Spawn a session runner for the given opts + working directory.

  Returns `{:ok, pid}` on success. The GenServer holds the OS port and
  manages the child process lifecycle.
  """
  @spec start_link(spawn_opts(), String.t()) :: GenServer.on_start()
  def start_link(opts, dir) do
    GenServer.start_link(__MODULE__, {opts, dir})
  end

  @doc "Kill the session with SIGTERM."
  @spec kill(pid()) :: :ok
  def kill(pid), do: GenServer.cast(pid, :kill)

  @doc "Kill the session with SIGKILL (after SIGTERM was insufficient)."
  @spec force_kill(pid()) :: :ok
  def force_kill(pid), do: GenServer.cast(pid, :force_kill)

  @doc "Write a line to the child process stdin."
  @spec write_stdin(pid(), String.t()) :: :ok
  def write_stdin(pid, data), do: GenServer.cast(pid, {:write_stdin, data})

  @doc "Update the session access token (sends refresh via stdin)."
  @spec update_access_token(pid(), String.t()) :: :ok
  def update_access_token(pid, token), do: GenServer.cast(pid, {:update_token, token})

  @doc "Return current session activity info."
  @spec get_activity(pid()) :: {session_activity() | nil, [session_activity()]}
  def get_activity(pid), do: GenServer.call(pid, :get_activity)

  @doc """
  Wait for the session to complete. Returns `session_done_status`.
  Blocks until the child process exits.
  """
  @spec await_done(pid()) :: session_done_status()
  def await_done(pid) do
    ref = GenServer.call(pid, :get_done_ref)

    receive do
      {:session_done, ^ref, status} -> status
    end
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init({opts, dir}) do
    session_id = opts.session_id
    verbose = Map.get(opts, :verbose, false)
    exec_path = Application.get_env(:claude_code, :claude_exec_path, "claude")
    sandbox = Application.get_env(:claude_code, :sandbox, false)

    args =
      build_args(opts, verbose) ++
        if debug_file = Map.get(opts, :debug_file) do
          safe_id = safe_filename_id(session_id)
          ["--debug-file", "#{debug_file}-#{safe_id}"]
        else
          []
        end ++
        if pm = Map.get(opts, :permission_mode), do: ["--permission-mode", pm], else: []

    env = build_env(opts, sandbox)

    Logger.debug(
      "[bridge:runner] Spawning sessionId=#{session_id} args=#{inspect(args)}"
    )

    port =
      Port.open(
        {:spawn_executable, exec_path},
        [
          :binary,
          :exit_status,
          {:args, args},
          {:cd, dir},
          {:env, env},
          {:line, 65_536}
        ]
      )

    done_ref = make_ref()

    {:ok,
     %__MODULE__{
       session_id: session_id,
       port: port,
       opts: opts,
       done_ref: done_ref,
       access_token: opts.access_token
     }}
  end

  @impl GenServer
  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    state = process_stdout_line(line, state)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    status =
      cond do
        code == 0 -> :completed
        # SIGTERM = 15, SIGINT = 2
        code in [130, 131, 143] -> :interrupted
        true -> :failed
      end

    Logger.debug(
      "[bridge:runner] sessionId=#{state.session_id} exit_status=#{code} -> #{status}"
    )

    # Notify all waiters
    if state.done_notifier do
      send(state.done_notifier, {:session_done, state.done_ref, status})
    end

    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_call(:get_done_ref, from, state) do
    {pid, _} = from
    {:reply, state.done_ref, %{state | done_notifier: pid}}
  end

  @impl GenServer
  def handle_call(:get_activity, _from, state) do
    {:reply, {state.current_activity, state.activities}, state}
  end

  @impl GenServer
  def handle_cast(:kill, state) do
    if is_port(state.port) and Port.info(state.port) != nil do
      Logger.debug("[bridge:runner] Sending SIGTERM to sessionId=#{state.session_id}")
      # Port.close sends SIGTERM to the OS process group
      Port.command(state.port, "")
      :os.kill(get_port_pid(state.port), :sigterm)
    end

    {:noreply, state}
  end

  def handle_cast(:force_kill, state) do
    if not state.sigkill_sent do
      case get_port_pid(state.port) do
        nil ->
          :ok

        os_pid ->
          Logger.debug("[bridge:runner] Sending SIGKILL to sessionId=#{state.session_id}")
          :os.kill(os_pid, :sigkill)
      end
    end

    {:noreply, %{state | sigkill_sent: true}}
  end

  def handle_cast({:write_stdin, data}, state) do
    if is_port(state.port) and Port.info(state.port) != nil do
      Port.command(state.port, data)
    end

    {:noreply, state}
  end

  def handle_cast({:update_token, token}, state) do
    msg =
      Jason.encode!(%{
        "type" => "update_environment_variables",
        "variables" => %{"CLAUDE_CODE_SESSION_ACCESS_TOKEN" => token}
      }) <> "\n"

    if is_port(state.port) and Port.info(state.port) != nil do
      Port.command(state.port, msg)
    end

    Logger.debug("[bridge:runner] Sent token refresh for sessionId=#{state.session_id}")
    {:noreply, %{state | access_token: token}}
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp build_args(opts, verbose) do
    base = [
      "--print",
      "--sdk-url", opts.sdk_url,
      "--session-id", opts.session_id,
      "--input-format", "stream-json",
      "--output-format", "stream-json",
      "--replay-user-messages"
    ]

    verbose_args = if verbose, do: ["--verbose"], else: []

    ccr_args =
      if Map.get(opts, :use_ccr_v2) do
        []
      else
        []
      end

    base ++ verbose_args ++ ccr_args
  end

  defp build_env(opts, sandbox) do
    base_env = System.get_env()

    env =
      base_env
      |> Map.delete("CLAUDE_CODE_OAUTH_TOKEN")
      |> Map.put("CLAUDE_CODE_ENVIRONMENT_KIND", "bridge")
      |> Map.put("CLAUDE_CODE_SESSION_ACCESS_TOKEN", opts.access_token)
      |> Map.put("CLAUDE_CODE_POST_FOR_SESSION_INGRESS_V2", "1")

    env = if sandbox, do: Map.put(env, "CLAUDE_CODE_FORCE_SANDBOX", "1"), else: env

    env =
      if Map.get(opts, :use_ccr_v2) and Map.get(opts, :worker_epoch) do
        env
        |> Map.put("CLAUDE_CODE_USE_CCR_V2", "1")
        |> Map.put("CLAUDE_CODE_WORKER_EPOCH", to_string(opts.worker_epoch))
      else
        env
      end

    # Convert to charlist tuples as required by Port.open/2 env option
    Enum.map(env, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)
  end

  defp process_stdout_line(line, state) do
    case Jason.decode(line) do
      {:ok, msg} ->
        state
        |> process_activities(msg)
        |> process_control_request(msg)
        |> process_user_message(msg)

      {:error, _} ->
        state
    end
  end

  defp process_activities(state, %{"type" => "assistant"} = msg) do
    content = get_in(msg, ["message", "content"]) || []

    activities =
      content
      |> Enum.flat_map(fn block ->
        now = System.system_time(:millisecond)

        case block do
          %{"type" => "tool_use", "name" => name, "input" => input} ->
            summary = tool_summary(name, input)
            [%{type: :tool_start, summary: summary, timestamp: now}]

          %{"type" => "text", "text" => text} when is_binary(text) and text != "" ->
            [%{type: :text, summary: String.slice(text, 0, 80), timestamp: now}]

          _ ->
            []
        end
      end)

    add_activities(state, activities)
  end

  defp process_activities(state, %{"type" => "result", "subtype" => subtype} = msg) do
    now = System.system_time(:millisecond)

    activity =
      case subtype do
        "success" ->
          %{type: :result, summary: "Session completed", timestamp: now}

        other ->
          errors = msg["errors"] || []
          err_summary = List.first(errors) || "Error: #{other}"
          %{type: :error, summary: err_summary, timestamp: now}
      end

    # Notify external handler
    if callback = get_in(state.opts, [:on_activity]) do
      callback.(state.session_id, activity)
    end

    add_activities(state, [activity])
  end

  defp process_activities(state, _msg), do: state

  defp add_activities(state, []), do: state

  defp add_activities(state, new_activities) do
    # Maintain ring buffer of last @max_activities
    combined = state.activities ++ new_activities
    trimmed = Enum.take(combined, -@max_activities)
    last = List.last(trimmed)

    Enum.each(new_activities, fn act ->
      if callback = get_in(state.opts, [:on_activity]) do
        callback.(state.session_id, act)
      end
    end)

    %{state | activities: trimmed, current_activity: last}
  end

  defp process_control_request(state, %{
         "type" => "control_request",
         "request" => %{"subtype" => "can_use_tool"}
       } = msg) do
    if callback = get_in(state.opts, [:on_permission_request]) do
      callback.(state.session_id, msg, state.access_token)
    end

    state
  end

  defp process_control_request(state, _), do: state

  defp process_user_message(state, %{"type" => "user"} = msg)
       when not state.first_user_message_seen do
    case extract_user_message_text(msg) do
      nil ->
        state

      text ->
        if callback = get_in(state.opts, [:on_first_user_message]) do
          callback.(text)
        end

        %{state | first_user_message_seen: true}
    end
  end

  defp process_user_message(state, _), do: state

  defp tool_summary(name, input) do
    verb = Map.get(@tool_verbs, name, name)

    target =
      input["file_path"] || input["filePath"] || input["pattern"] ||
        (is_binary(input["command"]) and String.slice(input["command"], 0, 60)) ||
        input["url"] || input["query"] || ""

    if target != "" and target != false, do: "#{verb} #{target}", else: verb
  end

  defp extract_user_message_text(msg) do
    # Skip tool-result messages, synthetic messages, and replays
    if msg["parent_tool_use_id"] != nil or msg["isSynthetic"] or msg["isReplay"] do
      nil
    else
      content = get_in(msg, ["message", "content"])

      text =
        cond do
          is_binary(content) -> content
          is_list(content) ->
            Enum.find_value(content, fn
              %{"type" => "text", "text" => t} when is_binary(t) -> t
              _ -> nil
            end)
          true -> nil
        end

      case text && String.trim(text) do
        nil -> nil
        "" -> nil
        t -> t
      end
    end
  end

  defp safe_filename_id(id) do
    Regex.replace(~r/[^a-zA-Z0-9_-]/, id, "_")
  end

  defp get_port_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      nil -> nil
    end
  end
end
