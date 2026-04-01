defmodule ClaudeCode.Commands.Rename do
  @moduledoc """
  Rename command — renames the current conversation session.

  Ported from:
    src/commands/rename/index.ts  (metadata)
    src/commands/rename/rename.ts (implementation)
    src/commands/rename/generateSessionName.ts (AI-generated title)

  ## Behaviour

  With a name argument (`/rename my new title`):
  - Saves the custom title to the JSONL transcript as a `custom-title` entry.
  - Persists the name as the session's agent name (shown in the prompt bar).
  - Syncs the title to the bridge session on claude.ai/code (best-effort,
    non-blocking) when a `bridge_session_id` is present in app state.
  - Updates the `standalone_agent_context` so the running REPL shows the new
    name immediately.

  Without arguments (`/rename`):
  - Calls an AI-powered session name generator that analyses the conversation
    messages and suggests a concise title (max ~60 chars, no quotes).
  - If the conversation is empty (no messages yet), returns an error asking
    the user to provide a name explicitly.

  ## Teammate guard

  If the session is running as a swarm teammate (identifiable via the
  `:is_teammate` flag in context) renaming is blocked with an error message:
  "Cannot rename: This session is a swarm teammate. Teammate names are set by
  the team leader."
  """

  @behaviour ClaudeCode.Commands.Command

  alias ClaudeCode.Utils.SessionStorage

  # ── Command behaviour callbacks ──────────────────────────────────────────

  @impl true
  def name, do: "/rename"

  @impl true
  def description, do: "Rename the current conversation"

  @impl true
  def aliases, do: []

  @impl true
  def execute(args, context) do
    if Map.get(context, :is_teammate, false) do
      {:error,
       "Cannot rename: This session is a swarm teammate. " <>
         "Teammate names are set by the team leader."}
    else
      do_rename(args, context)
    end
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp do_rename(args, context) do
    case args && String.trim(args) do
      "" ->
        generate_and_rename(context)

      nil ->
        generate_and_rename(context)

      new_name ->
        apply_rename(new_name, context)
    end
  end

  defp generate_and_rename(context) do
    messages = Map.get(context, :messages, [])

    if messages == [] do
      {:error,
       "Could not generate a name: no conversation context yet. Usage: /rename <name>"}
    else
      case generate_session_name(messages, context) do
        {:ok, generated_name} ->
          apply_rename(generated_name, context)

        {:error, reason} ->
          {:error, "Could not generate a session name: #{reason}"}
      end
    end
  end

  defp apply_rename(new_name, context) do
    session_id = Map.fetch!(context, :session_id)
    transcript_path = Map.fetch!(context, :transcript_path)

    # Persist the custom title to the JSONL file.
    case SessionStorage.save_custom_title(session_id, new_name, transcript_path) do
      :ok -> :ok
      {:error, reason} -> raise "Failed to save custom title: #{inspect(reason)}"
    end

    # Persist the agent name (shown in prompt bar).
    SessionStorage.save_agent_name(session_id, new_name, transcript_path)

    # Sync to bridge session (best-effort, non-blocking).
    maybe_sync_bridge_title(new_name, context)

    # Update in-memory app state.
    update_app_state(new_name, context)

    {:ok, "Session renamed to: #{new_name}"}
  end

  defp generate_session_name(messages, context) do
    # Delegates to an AI generation callback when provided by the host
    # (mirrors generateSessionName.ts which calls the Claude API with a
    # specific low-temperature prompt).
    case Map.get(context, :generate_session_name_fn) do
      nil ->
        # Fallback: derive a title from the first user message.
        first_user = Enum.find(messages, fn m -> Map.get(m, :type) == :user || Map.get(m, "type") == "user" end)
        content = get_in(first_user || %{}, [:message, :content]) || get_in(first_user || %{}, ["message", "content"])

        raw =
          cond do
            is_binary(content) -> content
            is_list(content) ->
              case Enum.find(content, fn b -> Map.get(b, "type") == "text" || Map.get(b, :type) == :text end) do
                %{"text" => t} -> t
                %{text: t} -> t
                _ -> ""
              end
            true -> ""
          end

        name =
          raw
          |> String.split("\n")
          |> List.first("")
          |> String.trim()
          |> String.slice(0, 60)

        if name == "" do
          {:error, "no first user message found"}
        else
          {:ok, name}
        end

      gen_fn when is_function(gen_fn) ->
        gen_fn.(messages)
    end
  end

  defp maybe_sync_bridge_title(new_name, context) do
    bridge_session_id = get_in(context, [:app_state, :repl_bridge_session_id])

    if bridge_session_id do
      # Fire and forget — do not block on bridge sync.
      Task.start(fn ->
        case Map.get(context, :update_bridge_session_title_fn) do
          nil -> :ok
          fn_ when is_function(fn_) -> fn_.(bridge_session_id, new_name)
        end
      end)
    end
  end

  defp update_app_state(new_name, context) do
    case Map.get(context, :set_app_state) do
      nil -> :ok
      set_fn when is_function(set_fn) ->
        set_fn.(fn prev ->
          Map.update(prev, :standalone_agent_context, %{name: new_name}, fn sac ->
            Map.put(sac || %{}, :name, new_name)
          end)
        end)
    end
  end
end
