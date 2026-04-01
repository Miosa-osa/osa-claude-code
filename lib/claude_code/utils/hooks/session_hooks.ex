defmodule ClaudeCode.Utils.Hooks.SessionHooks do
  @moduledoc """
  In-memory session-scoped hooks.

  Ported from: src/utils/hooks/sessionHooks.ts

  Session hooks are temporary, in-memory hooks that live for the duration of a
  single session or agent run.  They are never persisted to settings files.

  ## Types of session hooks

  - **Command / prompt / agent / HTTP hooks** — `HookCommand` maps stored in
    the session state. Accessible via `get_session_hooks/3`.
  - **Function hooks** — callbacks (`FunctionHookCallback`) that execute
    Elixir code in-process.  Stored separately and accessible via
    `get_session_function_hooks/3`.

  ## Data model

  The session store is a `Map<session_id, SessionStore>` embedded in `AppState`.
  Session hooks are stored inside a `Map` (not a plain map with spreading) so
  that mutator calls can be O(1) and avoid notifying store listeners on every
  change (matching the TS source comment about the `Map` optimization).

  ## Hook matchers

  Each event has a list of matchers; each matcher has a `:matcher` field (the
  pattern string) and a list of hooks.  When registering a hook, if a matcher
  with the same key already exists it is reused; otherwise a new one is created.
  """

  require Logger

  @type function_hook_callback ::
          ([map()] -> boolean() | {:ok, boolean()} | {:error, term()})

  @type function_hook :: %{
          type: :function,
          id: String.t() | nil,
          timeout: non_neg_integer() | nil,
          callback: function_hook_callback(),
          error_message: String.t(),
          status_message: String.t() | nil
        }

  @type session_hook_matcher :: %{
          matcher: String.t(),
          skill_root: String.t() | nil,
          hooks: [%{hook: map() | function_hook(), on_hook_success: function() | nil}]
        }

  @type session_store :: %{
          hooks: %{optional(String.t()) => [session_hook_matcher()]}
        }

  @type session_derived_hook_matcher :: %{
          matcher: String.t(),
          hooks: [map()],
          skill_root: String.t() | nil
        }

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Adds a command/prompt/agent/HTTP hook to the session.
  """
  @spec add_session_hook(function(), String.t(), String.t(), String.t(), map(), function() | nil, String.t() | nil) ::
          :ok
  def add_session_hook(set_app_state, session_id, event, matcher, hook, on_hook_success \\ nil, skill_root \\ nil) do
    add_hook_to_session(set_app_state, session_id, event, matcher, hook, on_hook_success, skill_root)
  end

  @doc """
  Adds a function hook to the session.

  Returns the hook ID (for later removal via `remove_function_hook/5`).
  """
  @spec add_function_hook(function(), String.t(), String.t(), String.t(), function_hook_callback(), String.t(), keyword()) ::
          String.t()
  def add_function_hook(set_app_state, session_id, event, matcher, callback, error_message, opts \\ []) do
    id = Keyword.get(opts, :id) || "function-hook-#{System.os_time(:millisecond)}-#{:rand.uniform(1_000_000)}"

    hook = %{
      type: :function,
      id: id,
      timeout: Keyword.get(opts, :timeout, 5_000),
      callback: callback,
      error_message: error_message,
      status_message: nil
    }

    add_hook_to_session(set_app_state, session_id, event, matcher, hook)
    id
  end

  @doc "Removes a function hook by ID."
  @spec remove_function_hook(function(), String.t(), String.t(), String.t()) :: :ok
  def remove_function_hook(set_app_state, session_id, event, hook_id) do
    set_app_state.(fn prev ->
      store = get_store(prev, session_id)

      if is_nil(store) do
        prev
      else
        event_matchers = Map.get(store.hooks, event, [])

        updated_matchers =
          event_matchers
          |> Enum.map(fn matcher ->
            updated_hooks =
              Enum.reject(matcher.hooks, fn h ->
                h.hook.type == :function and h.hook.id == hook_id
              end)

            if updated_hooks != [] do
              %{matcher | hooks: updated_hooks}
            else
              nil
            end
          end)
          |> Enum.reject(&is_nil/1)

        new_hooks =
          if updated_matchers != [] do
            Map.put(store.hooks, event, updated_matchers)
          else
            Map.delete(store.hooks, event)
          end

        put_store(prev, session_id, %{store | hooks: new_hooks})
      end
    end)

    Logger.debug("Removed function hook #{hook_id} for event #{event} in session #{session_id}")
    :ok
  end

  @doc "Removes a specific command/prompt hook from the session."
  @spec remove_session_hook(function(), String.t(), String.t(), map()) :: :ok
  def remove_session_hook(set_app_state, session_id, event, hook) do
    alias ClaudeCode.Utils.Hooks.HooksSettings

    set_app_state.(fn prev ->
      store = get_store(prev, session_id)

      if is_nil(store) do
        prev
      else
        event_matchers = Map.get(store.hooks, event, [])

        updated_matchers =
          event_matchers
          |> Enum.map(fn matcher ->
            updated_hooks =
              Enum.reject(matcher.hooks, fn h ->
                HooksSettings.hook_equal?(h.hook, hook)
              end)

            if updated_hooks != [] do
              %{matcher | hooks: updated_hooks}
            else
              nil
            end
          end)
          |> Enum.reject(&is_nil/1)

        new_hooks =
          if updated_matchers != [] do
            Map.put(store.hooks, event, updated_matchers)
          else
            Map.delete(store.hooks, event)
          end

        put_store(prev, session_id, %{store | hooks: new_hooks})
      end
    end)

    Logger.debug("Removed session hook for event #{event} in session #{session_id}")
    :ok
  end

  @doc """
  Returns all session hooks (command/prompt/agent/HTTP) for a session, keyed
  by event.  Optionally filtered to a single event.
  """
  @spec get_session_hooks(map(), String.t(), String.t() | nil) ::
          %{String.t() => [session_derived_hook_matcher()]}
  def get_session_hooks(app_state, session_id, event \\ nil) do
    store = get_store(app_state, session_id)

    if is_nil(store) do
      %{}
    else
      events = if event, do: [event], else: Map.keys(store.hooks)

      Map.new(
        Enum.flat_map(events, fn evt ->
          matchers = Map.get(store.hooks, evt, [])
          converted = convert_to_hook_matchers(matchers)
          if converted != [], do: [{evt, converted}], else: []
        end)
      )
    end
  end

  @doc """
  Returns all function hooks for a session, keyed by event.
  Optionally filtered to a single event.
  """
  @spec get_session_function_hooks(map(), String.t(), String.t() | nil) ::
          %{String.t() => [%{matcher: String.t(), hooks: [function_hook()]}]}
  def get_session_function_hooks(app_state, session_id, event \\ nil) do
    store = get_store(app_state, session_id)

    if is_nil(store) do
      %{}
    else
      events = if event, do: [event], else: Map.keys(store.hooks)

      Map.new(
        Enum.flat_map(events, fn evt ->
          matchers = Map.get(store.hooks, evt, [])
          function_matchers = extract_function_hooks(matchers)
          if function_matchers != [], do: [{evt, function_matchers}], else: []
        end)
      )
    end
  end

  @doc """
  Returns the full hook entry (including the `on_hook_success` callback) for a
  specific session hook.
  """
  @spec get_session_hook_callback(map(), String.t(), String.t(), String.t(), map() | function_hook()) ::
          %{hook: map() | function_hook(), on_hook_success: function() | nil} | nil
  def get_session_hook_callback(app_state, session_id, event, matcher_key, hook) do
    alias ClaudeCode.Utils.Hooks.HooksSettings
    store = get_store(app_state, session_id)

    if is_nil(store) do
      nil
    else
      event_matchers = Map.get(store.hooks, event, [])

      Enum.find_value(event_matchers, fn matcher_entry ->
        if matcher_entry.matcher == matcher_key or matcher_key == "" do
          Enum.find(matcher_entry.hooks, fn h ->
            HooksSettings.hook_equal?(h.hook, hook)
          end)
        end
      end)
    end
  end

  @doc "Clears all session hooks for a specific session."
  @spec clear_session_hooks(function(), String.t()) :: :ok
  def clear_session_hooks(set_app_state, session_id) do
    set_app_state.(fn prev ->
      delete_store(prev, session_id)
    end)

    Logger.debug("Cleared all session hooks for session #{session_id}")
    :ok
  end

  # ── Private ──────────────────────────────────────────────────────────────────

  @spec add_hook_to_session(function(), String.t(), String.t(), String.t(), map() | function_hook(), function() | nil, String.t() | nil) ::
          :ok
  defp add_hook_to_session(set_app_state, session_id, event, matcher, hook, on_hook_success \\ nil, skill_root \\ nil) do
    set_app_state.(fn prev ->
      store = get_store(prev, session_id) || %{hooks: %{}}
      event_matchers = Map.get(store.hooks, event, [])

      existing_idx =
        Enum.find_index(event_matchers, fn m ->
          m.matcher == matcher and m.skill_root == skill_root
        end)

      updated_matchers =
        if existing_idx do
          List.update_at(event_matchers, existing_idx, fn m ->
            %{m | hooks: m.hooks ++ [%{hook: hook, on_hook_success: on_hook_success}]}
          end)
        else
          event_matchers ++
            [
              %{
                matcher: matcher,
                skill_root: skill_root,
                hooks: [%{hook: hook, on_hook_success: on_hook_success}]
              }
            ]
        end

      new_store = %{store | hooks: Map.put(store.hooks, event, updated_matchers)}
      put_store(prev, session_id, new_store)
    end)

    Logger.debug("Added session hook for event #{event} in session #{session_id}")
    :ok
  end

  @spec convert_to_hook_matchers([session_hook_matcher()]) :: [session_derived_hook_matcher()]
  defp convert_to_hook_matchers(session_matchers) do
    Enum.map(session_matchers, fn sm ->
      command_hooks =
        sm.hooks
        |> Enum.map(& &1.hook)
        |> Enum.reject(fn h -> Map.get(h, :type) == :function end)

      %{
        matcher: sm.matcher,
        skill_root: sm.skill_root,
        hooks: command_hooks
      }
    end)
  end

  @spec extract_function_hooks([session_hook_matcher()]) :: [map()]
  defp extract_function_hooks(session_matchers) do
    session_matchers
    |> Enum.map(fn sm ->
      fn_hooks =
        sm.hooks
        |> Enum.map(& &1.hook)
        |> Enum.filter(fn h -> Map.get(h, :type) == :function end)

      %{matcher: sm.matcher, hooks: fn_hooks}
    end)
    |> Enum.reject(fn m -> m.hooks == [] end)
  end

  # These functions adapt to how AppState stores the session hooks Map.
  # In the TS source this is a `Map<string, SessionStore>` on the AppState.
  # We use a nested map: `app_state.session_hooks[session_id]`.

  @spec get_store(map(), String.t()) :: session_store() | nil
  defp get_store(app_state, session_id) do
    get_in(app_state, [:session_hooks, session_id])
  end

  @spec put_store(map(), String.t(), session_store()) :: map()
  defp put_store(app_state, session_id, store) do
    put_in(app_state, [:session_hooks, session_id], store)
  end

  @spec delete_store(map(), String.t()) :: map()
  defp delete_store(app_state, session_id) do
    update_in(app_state, [:session_hooks], &Map.delete(&1, session_id))
  end
end
