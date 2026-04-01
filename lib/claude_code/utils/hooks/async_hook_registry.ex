defmodule ClaudeCode.Utils.Hooks.AsyncHookRegistry do
  @moduledoc """
  Registry for pending asynchronous hooks.

  Ported from: src/utils/hooks/AsyncHookRegistry.ts

  Async hooks fire-and-forget during hook execution but may complete later.
  The registry tracks each pending hook by its `process_id` until the hook's
  shell command completes and the response has been delivered.

  ## Lifecycle

  1. `register_pending_async_hook/1` — called when a hook emits an async
     JSON response (e.g. `{"async": true, "asyncTimeout": 15000}`).
  2. `check_for_async_hook_responses/0` — called periodically; scans the
     registry for completed commands, extracts their sync-JSON output, fires
     `HookEvents.emit_hook_response/1`, and returns completed responses.
  3. `remove_delivered_async_hooks/1` — called after responses have been
     consumed to prune the registry.
  4. `finalize_pending_async_hooks/0` — called at session end to flush and
     cancel all pending hooks.

  ## State

  A single ETS table `@table` maps `process_id → PendingAsyncHook`.
  """

  use Agent

  require Logger

  alias ClaudeCode.Utils.Hooks.HookEvents

  @name __MODULE__
  @default_timeout_ms 15_000

  # ── Types ─────────────────────────────────────────────────────────────────

  @type pending_async_hook :: %{
          process_id: String.t(),
          hook_id: String.t(),
          hook_name: String.t(),
          hook_event: String.t(),
          tool_name: String.t() | nil,
          plugin_id: String.t() | nil,
          start_time: integer(),
          timeout: non_neg_integer(),
          command: String.t(),
          response_attachment_sent: boolean(),
          shell_command: map() | nil,
          stop_progress_interval: (() -> :ok)
        }

  # ── Agent ─────────────────────────────────────────────────────────────────

  @doc "Starts the async hook registry agent."
  @spec start_link(term()) :: Agent.on_start()
  def start_link(_opts) do
    Agent.start_link(fn -> %{hooks: %{}} end, name: @name)
  end

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Registers a pending async hook in the registry.

  `async_response` must contain the async timeout (defaults to 15 000 ms).
  """
  @spec register_pending_async_hook(map()) :: :ok
  def register_pending_async_hook(%{
        process_id: process_id,
        hook_id: hook_id,
        async_response: async_response,
        hook_name: hook_name,
        hook_event: hook_event,
        command: command,
        shell_command: shell_command,
        tool_name: tool_name,
        plugin_id: plugin_id
      }) do
    timeout = Map.get(async_response, :async_timeout, @default_timeout_ms)

    Logger.debug("Hooks: Registering async hook #{process_id} (#{hook_name}) with timeout #{timeout}ms")

    stop_fn =
      HookEvents.start_hook_progress_interval(%{
        hook_id: hook_id,
        hook_name: hook_name,
        hook_event: hook_event,
        get_output: fn ->
          output = get_shell_output(shell_command)
          {:ok, output}
        end,
        interval_ms: nil
      })

    hook = %{
      process_id: process_id,
      hook_id: hook_id,
      hook_name: hook_name,
      hook_event: hook_event,
      tool_name: tool_name,
      plugin_id: plugin_id,
      command: command,
      start_time: System.os_time(:millisecond),
      timeout: timeout,
      response_attachment_sent: false,
      shell_command: shell_command,
      stop_progress_interval: stop_fn
    }

    Agent.update(@name, fn state ->
      %{state | hooks: Map.put(state.hooks, process_id, hook)}
    end)

    :ok
  end

  @doc "Returns all pending async hooks that have not yet had their response attachment sent."
  @spec get_pending_async_hooks() :: [pending_async_hook()]
  def get_pending_async_hooks do
    Agent.get(@name, fn state ->
      state.hooks
      |> Map.values()
      |> Enum.reject(& &1.response_attachment_sent)
    end)
  end

  @doc """
  Scans the registry for completed hooks, extracts their sync JSON output,
  emits hook response events, and returns the completed hook payloads.

  Removes processed hooks from the registry.
  """
  @spec check_for_async_hook_responses() :: [map()]
  def check_for_async_hook_responses do
    hooks = Agent.get(@name, fn state -> Map.values(state.hooks) end)

    Logger.debug("Hooks: Found #{map_size(Agent.get(@name, & &1.hooks))} total hooks in registry")

    results =
      Enum.map(hooks, fn hook ->
        process_hook(hook)
      end)

    # Apply mutations
    {responses, to_remove} =
      Enum.reduce(results, {[], []}, fn result, {resp_acc, remove_acc} ->
        case result do
          {:remove, process_id} ->
            {resp_acc, [process_id | remove_acc]}

          {:response, payload, process_id} ->
            {[payload | resp_acc], [process_id | remove_acc]}

          :skip ->
            {resp_acc, remove_acc}
        end
      end)

    if to_remove != [] do
      Agent.update(@name, fn state ->
        %{state | hooks: Map.drop(state.hooks, to_remove)}
      end)
    end

    # Invalidate session env cache if a SessionStart hook completed
    if Enum.any?(responses, fn p -> Map.get(p, :hook_event) == "SessionStart" end) do
      Logger.debug("Invalidating session env cache after SessionStart hook completed")
      invalidate_session_env_cache()
    end

    Logger.debug("Hooks: checkForNewResponses returning #{length(responses)} responses")
    Enum.reverse(responses)
  end

  @doc "Removes delivered hooks from the registry by their process IDs."
  @spec remove_delivered_async_hooks([String.t()]) :: :ok
  def remove_delivered_async_hooks(process_ids) do
    Agent.update(@name, fn state ->
      to_keep =
        Enum.reduce(process_ids, state.hooks, fn pid, hooks ->
          case Map.get(hooks, pid) do
            %{response_attachment_sent: true} = hook ->
              Logger.debug("Hooks: Removing delivered hook #{pid}")
              hook.stop_progress_interval.()
              Map.delete(hooks, pid)

            _ ->
              hooks
          end
        end)

      %{state | hooks: to_keep}
    end)

    :ok
  end

  @doc "Finalizes all pending async hooks — flushes completed ones and cancels running ones."
  @spec finalize_pending_async_hooks() :: :ok
  def finalize_pending_async_hooks do
    hooks = Agent.get(@name, fn state -> Map.values(state.hooks) end)

    Enum.each(hooks, fn hook ->
      finalize_hook(hook, determine_exit_code(hook.shell_command), determine_outcome(hook.shell_command))
    end)

    Agent.update(@name, fn _ -> %{hooks: %{}} end)
    :ok
  end

  @doc "Clears all async hooks (for testing)."
  @spec clear_all_async_hooks() :: :ok
  def clear_all_async_hooks do
    Agent.update(@name, fn state ->
      Enum.each(Map.values(state.hooks), fn hook ->
        hook.stop_progress_interval.()
      end)

      %{hooks: %{}}
    end)

    :ok
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec process_hook(pending_async_hook()) :: {:response, map(), String.t()} | {:remove, String.t()} | :skip
  defp process_hook(hook) do
    shell_command = hook.shell_command

    if is_nil(shell_command) do
      Logger.debug("Hooks: Hook #{hook.process_id} has no shell command, removing from registry")
      hook.stop_progress_interval.()
      {:remove, hook.process_id}
    else
      status = Map.get(shell_command, :status)

      cond do
        status == :killed ->
          Logger.debug("Hooks: Hook #{hook.process_id} is #{status}, removing from registry")
          hook.stop_progress_interval.()
          {:remove, hook.process_id}

        status != :completed ->
          :skip

        hook.response_attachment_sent ->
          Logger.debug("Hooks: Skipping hook #{hook.process_id} - already delivered/sent or no stdout")
          hook.stop_progress_interval.()
          {:remove, hook.process_id}

        true ->
          stdout = get_stdout(shell_command)
          stderr = get_stderr(shell_command)
          exit_code = get_exit_code(shell_command)

          if String.trim(stdout) == "" do
            hook.stop_progress_interval.()
            {:remove, hook.process_id}
          else
            response = parse_sync_response(stdout)
            mark_hook_sent(hook.process_id)
            finalize_hook(hook, exit_code, if(exit_code == 0, do: :success, else: :error))

            {:response,
             %{
               process_id: hook.process_id,
               response: response,
               hook_name: hook.hook_name,
               hook_event: hook.hook_event,
               tool_name: hook.tool_name,
               plugin_id: hook.plugin_id,
               stdout: stdout,
               stderr: stderr,
               exit_code: exit_code
             }, hook.process_id}
          end
      end
    end
  end

  @spec parse_sync_response(String.t()) :: map()
  defp parse_sync_response(stdout) do
    stdout
    |> String.split("\n")
    |> Enum.find_value(%{}, fn line ->
      trimmed = String.trim(line)

      if String.starts_with?(trimmed, "{") do
        case Jason.decode(trimmed) do
          {:ok, parsed} when not is_map_key(parsed, "async") ->
            parsed

          _ ->
            nil
        end
      end
    end)
  end

  @spec finalize_hook(pending_async_hook(), non_neg_integer(), :success | :error | :cancelled) :: :ok
  defp finalize_hook(hook, exit_code, outcome) do
    hook.stop_progress_interval.()
    stdout = get_stdout(hook.shell_command)
    stderr = get_stderr(hook.shell_command)

    HookEvents.emit_hook_response(%{
      hook_id: hook.hook_id,
      hook_name: hook.hook_name,
      hook_event: hook.hook_event,
      output: stdout <> stderr,
      stdout: stdout,
      stderr: stderr,
      exit_code: exit_code,
      outcome: outcome
    })

    :ok
  end

  @spec mark_hook_sent(String.t()) :: :ok
  defp mark_hook_sent(process_id) do
    Agent.update(@name, fn state ->
      case Map.get(state.hooks, process_id) do
        nil -> state
        hook -> %{state | hooks: Map.put(state.hooks, process_id, %{hook | response_attachment_sent: true})}
      end
    end)

    :ok
  end

  @spec get_stdout(map() | nil) :: String.t()
  defp get_stdout(nil), do: ""
  defp get_stdout(shell_command), do: Map.get(shell_command, :stdout, "")

  @spec get_stderr(map() | nil) :: String.t()
  defp get_stderr(nil), do: ""
  defp get_stderr(shell_command), do: Map.get(shell_command, :stderr, "")

  @spec get_exit_code(map() | nil) :: non_neg_integer()
  defp get_exit_code(nil), do: 1
  defp get_exit_code(shell_command), do: Map.get(shell_command, :exit_code, 0)

  @spec determine_exit_code(map() | nil) :: non_neg_integer()
  defp determine_exit_code(nil), do: 1
  defp determine_exit_code(%{status: :completed} = sc), do: get_exit_code(sc)
  defp determine_exit_code(_), do: 1

  @spec determine_outcome(map() | nil) :: :success | :error | :cancelled
  defp determine_outcome(nil), do: :cancelled
  defp determine_outcome(%{status: :completed} = sc) do
    if get_exit_code(sc) == 0, do: :success, else: :error
  end
  defp determine_outcome(_), do: :cancelled

  @spec get_shell_output(map() | nil) :: %{stdout: String.t(), stderr: String.t(), output: String.t()}
  defp get_shell_output(nil) do
    %{stdout: "", stderr: "", output: ""}
  end

  defp get_shell_output(shell_command) do
    stdout = get_stdout(shell_command)
    stderr = get_stderr(shell_command)
    %{stdout: stdout, stderr: stderr, output: stdout <> stderr}
  end

  @spec invalidate_session_env_cache() :: :ok
  defp invalidate_session_env_cache do
    ClaudeCode.Utils.SessionEnvironment.invalidate_cache()
  rescue
    _ -> :ok
  end
end
